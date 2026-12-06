#if DEBUG
import AppKit
import Darwin
import MomentsCore
import QuartzCore
import SwiftData
import SwiftUI

/// UI-test-only, `-MomentsUITestPageProbe <folder>`: how long the main thread
/// is blocked during a first big import (with `-MomentsUITestStressLibrary`)
/// and when each page opens. The app drives itself, so the UI test does not
/// query it while it measures (accessibility queries run on the main thread).
///
/// Each step reports when the page settled (the end of the last main-thread
/// stretch of 50 ms or more before a quiet second and a half), plus the longest
/// stretch (what feels like a freeze), how many stretches passed 100 ms, the
/// main-thread time, the app's memory, and where the main thread spent it.
/// The report goes to `page-report.txt`; `page-report-done` marks the end.
///
/// With `-MomentsUITestPageProbeLaunch` the probe measures only the launch:
/// the UI test quits the app after the main run and opens the same on-disk
/// test store again, and this phase times it from the moment the process
/// started to the Library's first content and a quiet main thread. That run
/// writes `launch-report.txt` and `launch-report-done` instead.
///
/// A heartbeat thread rewrites `page-heartbeat.txt` every few seconds (the
/// phase, how long it has run, how many phases finished, and how long the
/// main thread has left a ping unanswered), so the CI watchdog can tell a slow
/// page from a stuck one. When the main thread stops answering it also writes
/// the main thread's stack to `page-stuck-main.txt`, which a report written on
/// the main thread could never contain.
@MainActor
enum PageProbe {
    private static var folder: URL?
    private static var container: ModelContainer?
    private static weak var selection: SelectionModel?
    private static weak var people: PeopleScanController?
    private static weak var stacks: PhotoStackAnalyzer?
    private static var observer: CFRunLoopObserver?
    private static var commitObserver: CFRunLoopObserver?
    /// What the system did to the app, marked on the timeline (see
    /// `observeSystemEvents`).
    private static var systemObservers: [NSObjectProtocol] = []
    private static var memoryPressure: DispatchSourceMemoryPressure?
    private static var wokeAt: CFTimeInterval = 0
    /// The main thread's and the Mac's counters when the run loop woke, so
    /// each stretch knows what it cost besides wall time (`StretchCost`).
    private static var wokeCost = StretchCost()
    /// The main thread, for its CPU time; taken on it when the probe starts.
    private static var mainThreadPort: mach_port_t = 0
    /// The same wake-up, for the last before-sleep observer (`commitObserver`).
    private static var commitWokeAt: CFTimeInterval = 0
    /// The stretch just appended still waits for its length with the commit.
    private static var stretchAwaitsCommit = false
    /// Busy stretches of the main run loop: when they ended and how long they took.
    private static var stretches: [Stretch] = []
    private static var report = ""
    private static var importPhase: Phase?
    private static var activePhaseStart: CFTimeInterval?
    private static var activePhaseToken: UInt64?
    private static var activePhaseName: String?
    private static var activeMetrics = Metrics()
    /// Events counted during the current phase, with their total and longest time.
    private static var tallies: [String: Tally] = [:]
    /// The named main-thread jobs of the current phase (`job`), so each long
    /// stall can say which of them ran inside it.
    private static var jobSpans: [JobSpan] = []
    private static var nextPhaseToken: UInt64 = 0
    private static var started = false
    /// Phases left out (`-MomentsUITestPageProbeSkip "Map,People"`): a page
    /// that freezes the app would otherwise hide every page after it.
    private static var skipped: Set<String> = []
    /// Read by the heartbeat thread.
    nonisolated private static let status = PageProbeStatus()
    /// Launch mode (`-MomentsUITestPageProbeLaunch`): the phase begun when
    /// the app started, measured from the process's start.
    private static var launchPhase: Phase?
    /// Folder import mode (`-MomentsUITestPageProbeImportFolder <folder>`):
    /// the folder of photo files imported the way Import Folder imports it.
    private static var importFolder: URL?
    private static weak var importer: ImportController?
    private static var reportName = "page-report"
    /// "viewer paging": set when the last page was turned.
    private static var pagingFinished = false
    /// "viewer paging": turns the open viewer answered.
    static var pagesTurned = 0
    /// "Library scroll": the display link driving it and its frame times.
    private static var scrollLink: CADisplayLink?
    private static var scrollTarget: ScrollTarget?
    private static weak var scrollView: NSScrollView?
    private static var scrollIntervals: [CFTimeInterval] = []
    private static var scrollLastFrame: CFTimeInterval = 0
    private static var scrollStarted: CFTimeInterval = 0
    private static var scrollFinished = false
    /// The distance the wheel events asked for, to set against how far the
    /// view went.
    private static var scrollAsked: CGFloat = 0
    /// Points per frame (a quick, steady flick) and the longest it runs.
    private static let scrollSpeed: CGFloat = 40
    private static let scrollSeconds: CFTimeInterval = 15

    /// One busy stretch of the main run loop, from waking up to going back
    /// to sleep.
    private struct Stretch {
        /// When the run loop's first before-sleep observer ran (this probe's).
        let end: CFTimeInterval
        /// From waking up to `end`: what the acceptance line is measured on.
        let length: CFTimeInterval
        /// From waking up to the last before-sleep observer, which runs after
        /// Core Animation has committed the frame: the stretch as the screen
        /// sees it.
        var withCommit: CFTimeInterval
        /// From waking up to `end`: the main thread's own CPU time and the
        /// memory traffic meanwhile.
        var cost: StretchCost? = nil

        var start: CFTimeInterval { end - length }
    }

    private struct Tally {
        var count = 0
        var seconds: Double = 0
        var longest: Double = 0
    }

    private struct JobSpan {
        let name: String
        let start: CFTimeInterval
        let end: CFTimeInterval
    }

    private struct Phase {
        let name: String
        let start: CFTimeInterval
        let footprint: UInt64
        let token: UInt64
    }

    private struct Metrics {
        var selectionToShell: CFTimeInterval?
        var firstContent: CFTimeInterval?
        var firstThumbnail: CFTimeInterval?
        var cancellationObserved = false
    }

    static var isEnabled: Bool { folder != nil }

    /// Page work captures this token when it starts. Events from a task that
    /// began during an earlier phase cannot satisfy the current phase.
    static var phaseToken: UInt64? { activePhaseToken }

    /// Moments worth placing on a timeline (a save seen, a revision moved, a
    /// regroup started or shown), kept whether or not a phase is active, so
    /// the after-import phase can also show what happened just before it.
    private static var events: [(time: CFTimeInterval, name: String)] = []

    /// Marks a moment for the after-import timeline. Ignored when the probe
    /// is off; capped so a long run cannot grow it without bound.
    static func event(_ name: @autoclosure () -> String) {
        guard isEnabled, events.count < 50_000 else { return }
        events.append((time: CACurrentMediaTime(), name: name()))
    }

    static func startIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-MomentsUITestPageProbe"), index + 1 < arguments.count else { return }
        // The probe writes a memory and search text: only ever into a test
        // store, never the user's library.
        guard arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestStoreDirectory") else { return }
        let url = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folder = url
        if let skip = arguments.firstIndex(of: "-MomentsUITestPageProbeSkip"), skip + 1 < arguments.count {
            skipped = Set(arguments[skip + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
        skipped = withLibraryPhases(skipped)
        MainThreadSampler.prepareForStuckStacks()
        startHeartbeat(folder: url)
        mainThreadPort = mach_thread_self()
        observeSystemEvents()
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated {
                if activity == .afterWaiting {
                    PageProbe.wokeAt = now
                    PageProbe.commitWokeAt = now
                    PageProbe.wokeCost = StretchCost.now(thread: PageProbe.mainThreadPort)
                    MainThreadSampler.stretchBegan()
                } else if PageProbe.wokeAt > 0 {
                    let length: CFTimeInterval = now - PageProbe.wokeAt
                    let cost: StretchCost = StretchCost.now(thread: PageProbe.mainThreadPort).since(PageProbe.wokeCost)
                    PageProbe.stretches.append(Stretch(end: now, length: length, withCommit: length, cost: cost))
                    PageProbe.stretchAwaitsCommit = true
                    PageProbe.wokeAt = 0
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        // Last of the before-sleep observers, after Core Animation commits the
        // frame (its observer has order 2,000,000), so the same stretch is
        // also known including the commit. The acceptance line keeps the
        // first measure; the report gives both.
        let commitObserver = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated {
                guard PageProbe.commitWokeAt > 0 else { return }
                let length: CFTimeInterval = now - PageProbe.commitWokeAt
                PageProbe.commitWokeAt = 0
                if PageProbe.stretchAwaitsCommit, let last = PageProbe.stretches.indices.last {
                    PageProbe.stretches[last].withCommit = length
                }
                PageProbe.stretchAwaitsCommit = false
                MainThreadSampler.stretchEnded(length: length)
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), commitObserver, .commonModes)
        self.commitObserver = commitObserver
        if arguments.contains("-MomentsUITestPageProbeLaunch") {
            beginLaunch()
        } else if let index = arguments.firstIndex(of: "-MomentsUITestPageProbeImportFolder"), index + 1 < arguments.count {
            importFolder = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            reportName = "import-report"
        }
    }

    /// Marks what the system did to the app: the app or its window made
    /// inactive or active, the window hidden, resized or moved to another
    /// screen, the screens asleep or awake, the appearance changed, memory
    /// pressure. A stall such a change sets off runs only SwiftUI and AppKit
    /// (the whole window drawn again), so it shows no named job; the mark
    /// beside it says what happened. Nothing here changes what the app does.
    private static func observeSystemEvents() {
        let marks: [(center: NotificationCenter, name: Notification.Name, label: String)] = [
            (NotificationCenter.default, NSApplication.didBecomeActiveNotification, "app became active"),
            (NotificationCenter.default, NSApplication.didResignActiveNotification, "app no longer active"),
            (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, "screen settings changed"),
            (NotificationCenter.default, NSWindow.didBecomeKeyNotification, "a window became key"),
            (NotificationCenter.default, NSWindow.didResignKeyNotification, "a window no longer key"),
            (NotificationCenter.default, NSWindow.didChangeOcclusionStateNotification, "a window's visibility changed"),
            (NotificationCenter.default, NSWindow.didResizeNotification, "a window resized"),
            (NotificationCenter.default, NSWindow.didChangeBackingPropertiesNotification, "a window moved to another screen scale"),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification, "screens asleep"),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification, "screens awake"),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification, "another space active"),
            (DistributedNotificationCenter.default(), Notification.Name("AppleInterfaceThemeChangedNotification"), "appearance changed"),
            (NotificationCenter.default, Notification.Name.NSProcessInfoPowerStateDidChange, "Low Power Mode switched")
        ]
        for mark in marks {
            let label: String = "system: " + mark.label
            let token: NSObjectProtocol = mark.center.addObserver(forName: mark.name, object: nil, queue: .main) { (_: Notification) in
                MainActor.assumeIsolated { PageProbe.event(label) }
            }
            systemObservers.append(token)
        }
        // A hot Mac pauses the face scan and its grouping (`FaceClustering
        // .isPowerPaused`), and a busy shared Mac can get hot.
        let thermal: NSObjectProtocol = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { (_: Notification) in
            let label: String = "system: thermal state " + PageProbe.thermalStateName(ProcessInfo.processInfo.thermalState)
            MainActor.assumeIsolated { PageProbe.event(label) }
        }
        systemObservers.append(thermal)
        let source: DispatchSourceMemoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak source] in
            let level: DispatchSource.MemoryPressureEvent = source?.data ?? []
            let name: String = level.contains(.critical) ? "critical" : (level.contains(.warning) ? "warning" : "normal")
            MainActor.assumeIsolated { PageProbe.event("system: memory pressure \(name)") }
        }
        source.resume()
        memoryPressure = source
    }

    nonisolated private static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Launch mode: one phase from the process's start (taken from the
    /// kernel, so the time before `main` counts too). The first stretch runs
    /// from that start to the run loop's first sleep: everything the app does
    /// before it can first answer an event.
    private static func beginLaunch() {
        reportName = "launch-report"
        let fromKernel: CFTimeInterval? = processStartMediaTime()
        let start: CFTimeInterval = fromKernel ?? CACurrentMediaTime()
        nextPhaseToken &+= 1
        let phase = Phase(name: "open a large library", start: start, footprint: 0, token: nextPhaseToken)
        launchPhase = phase
        begin(phase)
        if fromKernel == nil { note("the process start time could not be read: timed from the probe's start, so the launch time is understated") }
        // A test build keeps its thumbnails in a folder of its own process, so
        // this launch reads none from disk, as a real reopen would.
        note("thumbnails start cold: the test build's thumbnail folder is new for each launch")
        wokeAt = start
        commitWokeAt = start
        MainThreadSampler.start(interval: 4_000, covering: 120, keepingOnlyStretchesOf: 0.1)
        MainThreadSampler.stretchBegan()
    }

    /// When this process started, on the `CACurrentMediaTime` clock; nil
    /// when the kernel does not say.
    nonisolated private static func processStartMediaTime() -> CFTimeInterval? {
        let now: CFTimeInterval = CACurrentMediaTime()
        var info = kinfo_proc()
        var size: Int = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let started: timeval = info.kp_proc.p_un.__p_starttime
        let startedAt: Double = Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000
        let age: Double = Date().timeIntervalSince1970 - startedAt
        guard age > 0, age < 600 else { return nil }
        return now - age
    }

    /// The window is up; without a stress import the pages are measured now.
    static func attach(container: ModelContainer, selection: SelectionModel, people: PeopleScanController, stacks: PhotoStackAnalyzer, importer: ImportController? = nil, photos: PhotosImportController? = nil) {
        guard isEnabled, !started else { return }
        started = true
        self.importer = importer
        self.photosImport = photos
        self.container = container
        self.selection = selection
        self.people = people
        self.stacks = stacks
        // The store kind is named, so reports from an in-memory and an
        // on-disk store are not compared as like for like. The launch run
        // has its own label: the combined report holds both headers.
        let inMemory: Bool = container.configurations.contains { (configuration: ModelConfiguration) -> Bool in configuration.isStoredInMemoryOnly }
        let label: String = launchPhase != nil ? "launch probe" : importFolder != nil ? "import probe" : "page probe"
        // Notes written before the window (the launch's notes and memory steps) stay
        // after the header.
        report = "\(label): \(ProcessInfo.processInfo.processorCount) cores, \(StressLibrary.requestedCount.map { "\($0) synthetic photos" } ?? "no stress library"), store \(inMemory ? "in memory" : "on disk")\n" + report
        // Lets a log taken beside the probe (Core Data's SQL log) be cut down
        // to the queries the main thread ran.
        var threadID: UInt64 = 0
        pthread_threadid_np(nil, &threadID)
        report += "\(label) main thread id: \(threadID) (0x\(String(threadID, radix: 16)))\n"
        if !skipped.isEmpty { report += "skipped: \(skipped.sorted().joined(separator: ", "))\n" }
        // The bulk edits write the chapters' correction log: into the probe's
        // folder, never the app's own, and with no country lookup in the
        // app's caches.
        TripCorrectionRecorder.log = TripCorrectionLog(fileURL: folder?.appending(path: "trip-corrections.jsonl"))
        TripCorrectionRecorder.countryLookup = { _ in nil }
        if let launchPhase {
            Task { await runLaunch(launchPhase) }
            return
        }
        if let importFolder {
            Task { await runFolderImport(importFolder) }
            return
        }
        status.begin("waiting for the window")
        Task { await run() }
    }

    /// Launch mode: the Library on screen with its first content and a quiet
    /// main thread, as a person opening the app waits for it.
    private static func runLaunch(_ phase: Phase) async {
        let ending = await settle(phase, timeout: 180, quiet: 3, waitsForContent: true, until: { true }, describe: { "" })
        finish(phase, settled: ending.settled, timedOut: ending.timedOut)
        write()
        appendToPageReport()
        status.begin("done")
        if let folder { FileManager.default.createFile(atPath: folder.appending(path: "\(reportName)-done").path, contents: nil) }
    }

    /// The app's import controller. In folder import mode its imports and
    /// the place-name backfill after them name places with the synthetic
    /// geocoder and keep no geocode cache on disk, as the stress import
    /// does: no network lookups to time, nothing written to the user's
    /// Application Support.
    static func makeImportController() -> ImportController {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        let testing: Bool = arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestStoreDirectory")
        let synthetic: Bool = testing && arguments.contains("-MomentsUITestPageProbeImportFolder")
        let hold: String? = importHoldFile(arguments)
        guard synthetic || hold != nil else { return ImportController() }
        if synthetic {
            PlaceNameBackfillScheduler.shared.makeBackfill = { () -> PlaceNameBackfill in
                PlaceNameBackfill(geocoder: SyntheticGeocoder(), geocodeCache: ImportGeocodeCache(fileURL: nil))
            }
        }
        return ImportController(makeImporter: { () -> FolderImporter in
            let read = PageProbe.heldRead(hold)
            guard synthetic else { return FolderImporter(readMetadata: read) }
            return FolderImporter(geocoder: SyntheticGeocoder(), geocodeCache: ImportGeocodeCache(fileURL: nil), readMetadata: read)
        })
    }

    /// Reads a file's metadata; with a hold file, one import's reads after
    /// its first `ImportReadCount.heldAfter` wait while that file exists.
    /// One per import, so each import counts its own reads.
    private static func heldRead(_ hold: String?) -> @Sendable (URL) async throws -> ImportedMediaMetadata {
        let reads = ImportReadCount()
        return { (url: URL) async throws -> ImportedMediaMetadata in
            if let hold, await reads.next() > ImportReadCount.heldAfter {
                while FileManager.default.fileExists(atPath: hold) {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            return try await MediaMetadataReader().read(url: url)
        }
    }

    /// UI tests: `-MomentsUITestImportHoldFile <path>` holds each folder
    /// import after its first `ImportReadCount.heldAfter` files for as long
    /// as that file exists, so a test can pick another folder while a big
    /// one is surely still reading, however fast the Mac.
    private static func importHoldFile(_ arguments: [String]) -> String? {
        guard arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestStoreDirectory"),
              let index = arguments.firstIndex(of: "-MomentsUITestImportHoldFile"),
              index + 1 < arguments.count, arguments[index + 1].hasPrefix("/") else { return nil }
        return arguments[index + 1]
    }

    /// The app's Apple Photos import controller. With a stress library it
    /// reads a small synthetic Photos library (`newPhotosSource`) instead of
    /// PhotoKit, keeps its settings in a throwaway defaults suite and adds
    /// new photos without waiting, so the automatic import is measured
    /// through the app's own controller: the pages and the pre-build see it
    /// running as they would.
    static func makePhotosImportController() -> PhotosImportController {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        guard arguments.contains("-MomentsUITestPageProbe"), arguments.contains("-MomentsUITestStressLibrary"),
              arguments.contains("-MomentsUITesting") || arguments.contains("-MomentsUITestStoreDirectory"),
              let defaults = UserDefaults(suiteName: probePhotosDefaultsSuite) else {
            return PhotosImportController(importer: PhotosImporter(source: PhotoKitAssetSource()))
        }
        defaults.removePersistentDomain(forName: probePhotosDefaultsSuite)
        let importer = PhotosImporter(source: newPhotosSource, geocoder: SyntheticGeocoder(), geocodeCache: ImportGeocodeCache(fileURL: nil))
        // No waiting before it starts; "Added N new photos" stays as long
        // as it does for people, so the phase sees it go.
        let timing = PhotosAutoImportTiming(quiet: 0, longestWait: 0, idle: 0, afterLaunch: 0)
        return PhotosImportController(importer: importer, userDefaults: defaults, automaticTiming: timing)
    }

    private static let probePhotosDefaultsSuite = "Moments-PageProbe-AutoImport"
    /// The synthetic Photos library behind `makePhotosImportController()`.
    static let newPhotosSource = ProbeNewPhotosSource()
    private static weak var photosImport: PhotosImportController?

    /// Folder import mode: the folder imported as Import Folder imports it
    /// (files read, thumbnails, places, trips), then the face scan and burst
    /// search it sets off, each timed, with photos a second.
    private static func runFolderImport(_ source: URL) async {
        status.begin("waiting for the window")
        try? await Task.sleep(for: .seconds(2))
        let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: source.path)) ?? []
        let files: Int = names.filter { (name: String) -> Bool in name.lowercased().hasSuffix(".jpg") }.count
        report += "folder import: \(files) photo files\n"
        var started: CFTimeInterval = 0
        var ended: CFTimeInterval?
        var imported = 0
        await measure("folder import", timeout: 1800, quiet: 3, waitsForContent: false, sampleInterval: 4_000, keepingOnlyStretchesOf: 0.1) {
            started = CACurrentMediaTime()
            importer?.start(folder: source)
        } until: {
            guard let importer else { return true }
            if ended == nil, importer.state != .importing {
                let now: CFTimeInterval = CACurrentMediaTime()
                ended = now
                imported = importer.progress.completed
                let seconds: Double = max(now - started, 0.001)
                note(String(format: "folder import: %@, %d photos in %.1f s, %.1f photos a second", "\(importer.state)", imported, seconds, Double(imported) / seconds))
            }
            return ended != nil
        } describe: {
            "importing \(importer?.progress.completed ?? 0) of \(importer?.progress.total ?? 0)"
        }
        // Timed from the import's end to the last moment either was busy.
        let importEnded: CFTimeInterval = ended ?? CACurrentMediaTime()
        var lastBusy: CFTimeInterval = importEnded
        await measure("faces and bursts after folder import", timeout: 1800, quiet: 3, waitsForContent: false, sampleInterval: 4_000, keepingOnlyStretchesOf: 0.1) {} until: {
            let busy: Bool = people?.isScanning == true || stacks?.isRunning == true
            if busy { lastBusy = CACurrentMediaTime() }
            return !busy
        } describe: {
            "faces scanning \(people?.isScanning == true ? "yes" : "no"), bursts \(stacks?.isRunning == true ? "yes" : "no")"
        }
        let seconds: Double = max(lastBusy - importEnded, 0.001)
        let faces: Int = (try? container?.mainContext.fetchCount(FetchDescriptor<FaceObservation>())) ?? 0
        report += String(format: "note: after folder import: faces and bursts took %.1f s for %d photos (%.1f photos a second), %d faces found\n", seconds, imported, Double(imported) / seconds, faces)
        write()
        appendToPageReport()
        status.begin("done")
        if let folder { FileManager.default.createFile(atPath: folder.appending(path: "\(reportName)-done").path, contents: nil) }
    }

    static func importStarted() {
        guard isEnabled else { return }
        stretches.removeAll()
        nextPhaseToken &+= 1
        let phase = Phase(name: "first import", start: CACurrentMediaTime(), footprint: footprint(), token: nextPhaseToken)
        importPhase = phase
        begin(phase)
        // Import takes minutes: sampled densely, keeping only the stretches
        // of 100 ms or more, so the buffer holds every stall of it.
        MainThreadSampler.start(interval: 4_000, keepingOnlyStretchesOf: 0.1)
    }

    /// Called by a destination after its shell has appeared. The phase token
    /// keeps a delayed callback from an earlier page from being counted here.
    static func shellReady(token: UInt64?) { mark(\.selectionToShell, token: token) }

    /// Called after a destination's first useful content or first batch is
    /// ready. It is intentionally separate from shell appearance.
    static func contentReady(token: UInt64?) { mark(\.firstContent, token: token) }

    /// Called after a real thumbnail has been obtained or read from cache.
    static func thumbnailReady(token: UInt64?) { mark(\.firstThumbnail, token: token) }

    /// A page's note for the current phase, e.g. how much it drew. Ignored
    /// when no phase is active, so a stale task cannot pollute the report.
    static func note(_ line: String) {
        guard let name = activePhaseName, activePhaseStart != nil else { return }
        report += "note (\(name)): \(line)\n"
        write()
    }

    /// Counts an event in the current phase, with the time it took; printed when the phase ends, largest total
    /// first, with the longest single one. Ignored when no phase is active.
    static func tally(_ key: String, seconds: Double = 0) {
        guard activePhaseName != nil, activePhaseStart != nil else { return }
        // A long job that ran off the main thread is marked when it reports
        // here (on the main thread): what it hands over can set off a stall
        // that runs no named job.
        if seconds >= 0.1, key.contains("off main") {
            event(String(format: "finished: %@ (%.0f ms)", key, seconds * 1000))
        }
        var entry: Tally = tallies[key] ?? Tally()
        entry.count += 1
        entry.seconds += seconds
        entry.longest = max(entry.longest, seconds)
        tallies[key] = entry
    }

    /// A named job that ran on the main thread from `start` (a
    /// `CACurrentMediaTime()` the caller took) until now: counted like a
    /// tally, and remembered with its time span, so each long stall lists the
    /// jobs that ran inside it. Ignored when no phase is active.
    static func job(_ key: String, since start: CFTimeInterval) {
        guard activePhaseName != nil, activePhaseStart != nil else { return }
        let end: CFTimeInterval = CACurrentMediaTime()
        tally(key, seconds: end - start)
        // Sub-millisecond jobs cannot explain a stall; a cap keeps a phase
        // with a runaway job from growing without bound.
        guard end - start >= 0.0005, jobSpans.count < 200_000 else { return }
        jobSpans.append(JobSpan(name: key, start: start, end: end))
    }

    /// SwiftUI's own account of why a page's body ran (`View._printChanges()`,
    /// which prints to standard output: a property, `@self` for a new value
    /// from the parent, `@dependencies` for the environment or an observed
    /// object), caught here and counted per phase, and marked so the long
    /// stalls list it. Only while a phase runs; `printChanges` is called on
    /// the main thread, inside the body, as SwiftUI needs.
    static func noteBodyChanges(_ printChanges: () -> Void) {
        guard activePhaseName != nil, activePhaseStart != nil else { return }
        fflush(stdout)
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return }
        let saved: Int32 = dup(STDOUT_FILENO)
        guard saved >= 0 else {
            close(ends[0])
            close(ends[1])
            return
        }
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        _ = dup2(ends[1], STDOUT_FILENO)
        printChanges()
        fflush(stdout)
        _ = dup2(saved, STDOUT_FILENO)
        close(saved)
        close(ends[1])
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count: Int = read(ends[0], &buffer, buffer.count)
            if count <= 0 { break }
            bytes.append(contentsOf: buffer[0..<count])
        }
        close(ends[0])
        let text = String(decoding: bytes, as: UTF8.self)
        for line in text.split(separator: "\n") where !line.isEmpty {
            let cause: String = String(line.prefix(160))
            tally("body changes: " + cause)
            event("body: " + cause)
        }
    }

    /// Called by a page task from its cancellation path. Projection saves do
    /// not count: they are source changes, not proof that page work stopped.
    static func cancellationObserved(token: UInt64?) {
        guard activePhaseStart != nil, token == activePhaseToken else { return }
        activeMetrics.cancellationObserved = true
    }

    static func importFinished(summary: String) {
        guard isEnabled, let phase = importPhase else { return }
        report += summary + "\n"
        finish(phase, settled: CACurrentMediaTime(), timedOut: false)
        importPhase = nil
    }

    private static func run() async {
        // A stress import measures itself; the pages wait for it and for the
        // background work it starts (faces, bursts, place names).
        if StressLibrary.requestedCount != nil {
            while StressLibrary.stage != .finished { try? await Task.sleep(for: .milliseconds(200)) }
            await measure("after import (faces, bursts, place names)", timeout: 600, quiet: 3, waitsForContent: false, sampleInterval: 4_000, keepingOnlyStretchesOf: 0.1) {} until: {
                people?.isScanning != true && stacks?.isRunning != true
            } describe: {
                "faces scanning \(people?.isScanning == true ? "yes" : "no"), bursts \(stacks?.isRunning == true ? "yes" : "no")"
            }
        } else {
            try? await Task.sleep(for: .seconds(2))
        }
        // The large map is opened the way a small map opens it, then left.
        await measure("Map") { selection?.showMap(title: "Map", itemIDs: nil) }
        let destinations: [(String, SidebarDestination)] = [
            ("Chapters", .trips), ("Library", .library)
        ]
        for (name, destination) in destinations {
            await measure(name) { selection?.requestedDestination = destination }
        }
        if let photo = newestPhotoID() {
            // Closing the viewer changes nothing on the page, so the Library
            // must not regroup during it. The background place naming (and
            // the chapter renaming at its end) saves photos and chapters when
            // it finishes, minutes after the import, at no set time: landing
            // in "viewer close", it regrouped the Library there and made that
            // phase report content on some runs and not others. It is let
            // finish first, as before "write a memory".
            if ran("viewer open") || ran("viewer close") { await waitForPlaceNames(limit: 300) }
            await measure("viewer open") { selection?.openViewer(photo, in: [photo]) }
            await measure("viewer close", waitsForContent: false) { selection?.viewerRequest = nil }
        }
        await measure("Chapters again") { selection?.requestedDestination = .trips }
        if let trip = largestTripID() {
            // As a click does: the chapter's page rises in with its animation.
            await measure("chapter with most photos") { withAnimation(Motion.open) { selection?.openTripID = trip } }
            await measure("back to chapters", waitsForContent: ran("chapter with most photos")) { withAnimation(Motion.close) { selection?.openTripID = nil } }
        }
        await measure("Library again") { selection?.requestedDestination = .library }
        // People: one person's photos, as a click on a face in the people row
        // opens them, and back. The faces are looked up before the phase.
        if let person = mostPhotographedPerson() {
            await measure("person photos") {
                selection?.showInLibrary(person.photoIDs, title: person.name, personID: person.id)
            }
            // The window's back button, through the same action a click on
            // it runs (Views.goBack), so the way back restores the scroll.
            await measure("back from person photos", waitsForContent: ran("person photos")) {
                NotificationCenter.default.post(name: PageProbe.pressBack, object: nil)
                // A build from before the window answered the probe (a
                // measure_ref run): leave the person's photos directly.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    guard PageProbe.activePhaseName == "back from person photos", selection?.libraryScope != nil else { return }
                    PageProbe.note("Back was not answered; the scope was cleared instead")
                    selection?.libraryScope = nil
                }
            }
        }
        // Searching the Library: words pasted in at once (photo notes), then a
        // place name typed a letter at a time, each cleared afterwards.
        await measure("Library search") { setSearch("Synthetic photo") }
        // A clearing step alone (its search skipped) changes nothing on the
        // page, so it does not wait for content that never comes.
        await measure("Library search cleared", waitsForContent: ran("Library search")) { setSearch("") }
        typingFinished = false
        await measure("Library search typing") {
            Task { @MainActor in
                var typed = ""
                for letter in "City 42" {
                    typed.append(letter)
                    PageProbe.setSearch(typed)
                    try? await Task.sleep(for: .milliseconds(150))
                }
                PageProbe.typingFinished = true
            }
        } until: {
            typingFinished
        } describe: {
            "typing the search"
        }
        await measure("Library search typing cleared", waitsForContent: ran("Library search typing")) { setSearch("") }
        // A memory written on the newest photo without one (not a screen
        // image) and saved the way the memory editor saves one, with the
        // Library on screen. The photo is found before the phase starts, and
        // the background place naming is let finish first: neither is part of
        // what writing a memory costs.
        if ran("write a memory"), let photo = newestPhotoWithoutMemory() {
            await waitForPlaceNames()
            // Held open 5 s: what a save sets off a moment later (the
            // Chapters pre-build two seconds after it) belongs to writing a
            // memory too, and would otherwise fall between two phases.
            let written: CFTimeInterval = CACurrentMediaTime() + 0.3
            await measure("write a memory", waitsForContent: false) {
                writeMemory(on: photo)
            } until: {
                CACurrentMediaTime() - written > 5
            } describe: {
                "staying on the Library 5 s after the save"
            }
        }
        // Paging through 20 photos in the large viewer, a turn every quarter
        // second, the way the right arrow turns them. The viewer is opened on
        // the newest photos before the phase and closed after it.
        if ran("viewer paging") {
            let photos: [String] = newestPhotoIDs(limit: 21)
            if photos.count > 1 {
                selection?.openViewer(photos[0], in: photos)
                try? await Task.sleep(for: .seconds(2))
                pagingFinished = false
                pagesTurned = 0
                await measure("viewer paging", waitsForContent: false) {
                    Task { @MainActor in
                        for _ in 1..<photos.count {
                            NotificationCenter.default.post(name: PageProbe.pageViewer, object: nil)
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                        // A build whose viewer does not answer the probe
                        // (a measure_ref from before it) turns nothing.
                        PageProbe.note("pages turned: \(PageProbe.pagesTurned) of \(photos.count - 1)")
                        PageProbe.pagingFinished = true
                    }
                } until: {
                    pagingFinished
                } describe: {
                    "turning pages"
                }
                selection?.viewerRequest = nil
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Scrolling the whole Library down from the top at a steady speed,
        // driven by the display link, for at most `scrollSeconds`.
        if ran("Library scroll") {
            selection?.libraryScope = nil
            selection?.requestedDestination = .library
            try? await Task.sleep(for: .seconds(1))
            // To the top before the phase, so the jump is not measured.
            if let scroll = libraryScrollView() {
                let clip: NSClipView = scroll.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
                scroll.reflectScrolledClipView(clip)
                try? await Task.sleep(for: .seconds(1))
            }
            scrollFinished = false
            scrollStarted = 0
            await measure("Library scroll", timeout: scrollSeconds + 30, waitsForContent: false) {
                startScroll()
            } until: {
                if !scrollFinished, scrollStarted > 0, CACurrentMediaTime() - scrollStarted > scrollSeconds + 5 {
                    endScroll(reason: "the display link stopped calling")
                }
                return scrollFinished
            } describe: {
                "scrolling"
            }
        }
        // Bulk edits and face corrections, each through the calls the app's
        // own commands make, with the Library on screen.
        if let context = container?.mainContext {
            selection?.libraryScope = nil
            selection?.requestedDestination = .library
            try? await Task.sleep(for: .seconds(1))
            await bulkEdits(context: context)
            await faceEdits(context: context)
            await photosAutoImport()
        }
        if let container {
            await sharingPhases(container: container)
        }
        // Last: it drops the thumbnails and the search index to weigh them.
        memoryWeighed = false
        await measure("memory by part", waitsForContent: false) {
            Task { @MainActor in
                await memoryByPart()
                PageProbe.memoryWeighed = true
            }
        } until: {
            memoryWeighed
        } describe: {
            "weighing"
        }
        write()
        status.begin("done")
        if let folder { FileManager.default.createFile(atPath: folder.appending(path: "\(reportName)-done").path, contents: nil) }
    }

    /// 500 photos moved into another chapter as "Add photos" moves them, and
    /// the move undone; 200 photos deleted as the Delete key deletes them,
    /// and the delete undone; then the chapters found again, as a change to
    /// the known places sets off. The photos are picked before each phase.
    /// The bulk move's Undo, and the last bulk phase the edit worker
    /// finished (by number, so a phase that timed out cannot end the next).
    private static var bulkMoveUndo: TripEdits.Undo?

    /// The edit worker's own steps, timed off the main thread, as tallies
    /// of the current phase ("worker …").
    private static func tallyWorkerSteps() {
        for (name, seconds) in TripEditTimings.take() { tally("worker " + name, seconds: seconds) }
    }
    private static var bulkPhasesStarted = 0
    private static var bulkPhaseFinished = 0

    private static func bulkEdits(context: ModelContext) async {
        TripEditTimings.setEnabled(true)
        defer { TripEditTimings.setEnabled(false) }
        let allTrips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let trips: [Trip] = allTrips.sorted { (left: Trip, right: Trip) -> Bool in left.items.count > right.items.count }
        if trips.count >= 2, ran("move 500 photos to another chapter") || ran("undo the move") {
            let target: Trip = trips[1]
            var moving: [String] = []
            for trip in trips where trip.id != target.id && moving.count < 500 {
                for item in trip.items where item.deletedAt == nil && !item.isScreenshot && moving.count < 500 {
                    moving.append(item.id)
                }
            }
            report += "note: moving \(moving.count) photos into a chapter of \(target.items.count)\n"
            if let container {
                // As the Chapters page does it: on the edit worker, off the
                // main thread; the phase lasts until the worker is done and
                // the main thread has settled after its save.
                let targetID: String = target.id
                let ids: [String] = moving
                bulkPhasesStarted += 1
                let movePhase: Int = bulkPhasesStarted
                await measure("move 500 photos to another chapter", waitsForContent: false) {
                    Task { @MainActor in
                        let undo: TripEdits.Undo = await BackgroundTripEdits.edit(container: container) { (session: TripEdits.Session) -> Void in
                            guard let trip = session.trip(id: targetID) else { return }
                            TripEdits.add(ids, to: trip, session: session)
                        }
                        PageProbe.bulkMoveUndo = undo
                        PageProbe.tallyWorkerSteps()
                        PageProbe.bulkPhaseFinished = max(PageProbe.bulkPhaseFinished, movePhase)
                    }
                } until: {
                    bulkPhaseFinished >= movePhase
                } describe: {
                    "moving on the edit worker"
                }
                let undo: TripEdits.Undo = bulkMoveUndo ?? TripEdits.Undo()
                if bulkMoveUndo == nil { note("the move had not finished: undo has nothing to put back") }
                bulkPhasesStarted += 1
                let undoPhase: Int = bulkPhasesStarted
                await measure("undo the move", waitsForContent: false) {
                    Task { @MainActor in
                        await BackgroundTripEdits.undo(undo, container: container)
                        PageProbe.tallyWorkerSteps()
                        PageProbe.bulkPhaseFinished = max(PageProbe.bulkPhaseFinished, undoPhase)
                    }
                } until: {
                    bulkPhaseFinished >= undoPhase
                } describe: {
                    "undoing on the edit worker"
                }
                bulkMoveUndo = nil
            } else {
                note("no store: the bulk move was not measured")
            }
        }
        let deleting: [String] = newestPhotoIDs(limit: 200)
        if !deleting.isEmpty, let selection {
            await measure("delete 200 photos", waitsForContent: false) {
                PhotoDeletion.perform(deleting, selection: selection, context: context, undoManager: nil)
            }
            let notice: DeletionNotice? = selection.lastDeletion
            await measure("undo the delete", waitsForContent: false) {
                if let notice {
                    PhotoDeletion.undo(notice, selection: selection, context: context, undoManager: nil)
                } else {
                    // The delete phase was skipped: nothing to bring back.
                    note("nothing was deleted")
                }
            }
        }
        // As a change to the known places does it: on the edit worker; the
        // phase lasts until the worker is done and the main thread settled.
        bulkPhasesStarted += 1
        let regroupPhase: Int = bulkPhasesStarted
        await measure("regroup chapters", waitsForContent: false) {
            let regrouping: Task<Void, Never> = KnownPlaceStore.regroupInBackground(context: context)
            Task { @MainActor in
                await regrouping.value
                PageProbe.tallyWorkerSteps()
                PageProbe.bulkPhaseFinished = max(PageProbe.bulkPhaseFinished, regroupPhase)
            }
        } until: {
            bulkPhaseFinished >= regroupPhase
        } describe: {
            "regrouping on the edit worker"
        }
    }

    /// Twenty photos that iCloud brought into Apple Photos, added by
    /// themselves as the automatic import adds them: a change from a small
    /// synthetic Photos library (its photos join the stress library's), the
    /// import into the whole library, the chapters they join and the work it
    /// sets off (faces, place names), until "Added 20 new photos" has gone
    /// and the main thread settles. The first import's own line stays in the
    /// status rows meanwhile, as it does for people who did not close it. The
    /// import controller is the app's own (see `makePhotosImportController`),
    /// with no waiting before it starts and its settings in a throwaway
    /// defaults suite.
    private static func photosAutoImport() async {
        let name = "add 20 new photos from Apple Photos"
        guard ran(name) else { return }
        guard let controller = photosImport else {
            note("auto import: no Apple Photos import controller")
            return
        }
        defer { UserDefaults(suiteName: probePhotosDefaultsSuite)?.removePersistentDomain(forName: probePhotosDefaultsSuite) }
        // The import this library last had from Photos; not timed. Then
        // what it set off (faces, bursts) ends before the phase starts.
        controller.start(selection: .all)
        while controller.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        guard controller.state == .finished else {
            note("auto import: the first import ended as \(controller.state)")
            return
        }
        try? await Task.sleep(for: .seconds(2))
        for _ in 0..<600 where people?.isScanning == true || stacks?.isRunning == true {
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .seconds(3))
        let source = newPhotosSource
        await measure(name, timeout: 180, quiet: 3, waitsForContent: false, sampleInterval: 4_000, keepingOnlyStretchesOf: 0.1) {
            source.addNewPhotos(20)
        } until: {
            controller.isAutomaticImport && controller.state != .importing && !AutomaticPhotosImportBar.showsResult(controller) && people?.isScanning != true
        } describe: {
            "automatic import \(controller.isAutomaticImport ? "started" : "waiting"), \(controller.state), line \(controller.showsResult ? "showing" : "gone"), faces scanning \(people?.isScanning == true ? "yes" : "no")"
        }
        note("auto import: \(controller.summary?.importedCount ?? 0) added, \(controller.isAutomaticImport ? "by itself" : "not started")")
    }

    /// A face moved from the person on the most photos to another named
    /// person, and undone; another of their faces given a new name, and
    /// undone. Each saves as the viewer's face menu does.
    private static func faceEdits(context: ModelContext) async {
        guard let first = mostPhotographedPerson() else {
            report += "note: no person with photos, so no face corrections\n"
            return
        }
        let firstID: String? = first.id
        var facesDescriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID == firstID })
        facesDescriptor.fetchLimit = 2
        let faces: [FaceObservation] = (try? context.fetch(facesDescriptor)) ?? []
        let people: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        let other: Person? = people.first { (person: Person) -> Bool in
            person.id != first.id && !person.hidden && !(person.name ?? "").isEmpty
        }
        if let face = faces.first, let other {
            var moved: FaceCorrection.Snapshot?
            await measure("move a face to another person", waitsForContent: false) {
                moved = FaceCorrection.reassign(face, to: other)
                context.saveOrReport()
            }
            let snapshot: FaceCorrection.Snapshot? = moved
            await measure("undo the face move", waitsForContent: false) {
                if let snapshot {
                    FaceCorrection.restore(snapshot, context: context)
                    context.saveOrReport()
                }
            }
        } else {
            report += "note: no second named person, so no face move\n"
        }
        if let face = faces.last {
            var named: FaceCorrection.Snapshot?
            await measure("name a face", waitsForContent: false) {
                named = FaceCorrection.reassign(face, toName: "Probe Person", people: people, context: context)
                context.saveOrReport()
            }
            let snapshot: FaceCorrection.Snapshot? = named
            await measure("undo the naming", waitsForContent: false) {
                if let snapshot {
                    FaceCorrection.restore(snapshot, context: context)
                    context.saveOrReport()
                }
            }
        }
    }

    // MARK: Sharing on (simulated)

    private static var probeSync: PageProbeSync?
    private static var syncWait: Task<Void, Never>?
    private static var syncRunning: Task<Void, Never>?
    /// Passes queued or running: a pass queued behind another counts from
    /// when it is queued, so the wait below covers the whole chain.
    private static var syncPassesOutstanding = 0
    private static var syncGeneration = 0
    private static var syncPassPending = false
    private static var syncPassesDone = 0
    /// Synced rows saved since the last pass took them.
    private static var syncChanges = SyncLocalChanges()

    /// Sharing on, without iCloud (`PageProbeSync`): the twenty chapters
    /// with the most photos shared, the first sync, then a memory written on
    /// a shared photo and the sync pass its save sets off. As in
    /// `SharingController`, any save of synced records from another context starts a pass two
    /// seconds later, one pass at a time.
    private static func sharingPhases(container: ModelContainer) async {
        guard ran("sharing on: first sync") || ran("sharing on: write a memory"), let folder else { return }
        let context: ModelContext = container.mainContext
        let allTrips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let shared: [Trip] = Array(allTrips.sorted { (left: Trip, right: Trip) -> Bool in left.items.count > right.items.count }.prefix(20))
        let sharedIDs: Set<String> = Set(shared.map { (trip: Trip) -> String in trip.id })
        let sharedPhotos: Int = shared.reduce(0) { (sum: Int, trip: Trip) -> Int in sum + trip.items.count }
        let sync: PageProbeSync
        do {
            sync = try PageProbeSync(container: container, folder: folder.appending(path: "sync-state", directoryHint: .isDirectory), scope: .selectedTrips(sharedIDs))
        } catch {
            report += "note: simulated sharing could not start: \(error)\n"
            return
        }
        report += "note: sharing \(shared.count) chapters with \(sharedPhotos) photos (simulated, no iCloud)\n"
        probeSync = sync
        syncPassesDone = 0
        let syncContext: ObjectIdentifier = sync.contextID
        // No queue, as the store's observer: a save on another thread never
        // waits for the main thread (see `LibraryStore.start`).
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { (notification: Notification) in
            // Faces, scan records and the like never leave this Mac.
            guard SyncSaveFilter.touchesSyncedRecords(notification.userInfo) else { return }
            let changes: SyncLocalChanges = SyncSaveFilter.changes(in: notification.userInfo)
            let source: ObjectIdentifier? = notification.object.map { (object: Any) -> ObjectIdentifier in ObjectIdentifier(object as AnyObject) }
            guard source != syncContext else { return }
            let take: @Sendable () -> Void = {
                MainActor.assumeIsolated {
                    PageProbe.syncChanges.merge(changes)
                    PageProbe.scheduleSyncPass(after: 2)
                }
            }
            if Thread.isMainThread { take() } else { DispatchQueue.main.async(execute: take) }
        }
        await measure("sharing on: first sync", timeout: 600, waitsForContent: false) {
            scheduleSyncPass(after: 0)
        } until: {
            syncPassesDone >= 1 && !syncPassPending
        } describe: {
            "syncing"
        }
        if let photo = shared.first?.items.first(where: { (item: MediaItem) -> Bool in item.deletedAt == nil && item.memories.isEmpty }) {
            let expected: Int = syncPassesDone + 1
            await measure("sharing on: write a memory", timeout: 180, waitsForContent: false) {
                writeMemory(on: photo)
            } until: {
                syncPassesDone >= expected && !syncPassPending
            } describe: {
                "waiting for the sync pass"
            }
        }
        NotificationCenter.default.removeObserver(observer)
        syncWait?.cancel()
        // A pass still running is waited for, but not for ever: past two
        // minutes it is left to finish off the main thread and named, so a
        // slow pass shows in the report instead of stopping the run.
        let waitStarted: CFTimeInterval = CACurrentMediaTime()
        while syncPassesOutstanding > 0, CACurrentMediaTime() - waitStarted < 120 {
            try? await Task.sleep(for: .milliseconds(200))
        }
        if syncPassesOutstanding > 0 {
            report += String(format: "note: a sync pass was still running %.0f s after the sharing phases; left running\n", CACurrentMediaTime() - waitStarted)
            write()
        }
        probeSync = nil
    }

    private static func scheduleSyncPass(after seconds: Double) {
        guard let sync = probeSync else { return }
        syncWait?.cancel()
        syncGeneration += 1
        let generation: Int = syncGeneration
        syncPassPending = true
        syncWait = Task { @MainActor in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled else { return }
            let previous: Task<Void, Never>? = PageProbe.syncRunning
            PageProbe.syncPassesOutstanding += 1
            let run = Task { @MainActor in
                await previous?.value
                let changes: SyncLocalChanges = PageProbe.syncChanges
                PageProbe.syncChanges = SyncLocalChanges()
                let pass: PageProbeSync.Pass = await sync.pass(changes: changes)
                PageProbe.syncPassesOutstanding -= 1
                PageProbe.syncPassFinished(pass)
            }
            PageProbe.syncRunning = run
            await run.value
            if generation == PageProbe.syncGeneration { PageProbe.syncPassPending = false }
        }
    }

    private static func syncPassFinished(_ pass: PageProbeSync.Pass) {
        syncPassesDone += 1
        tally("sync pass (off main)", seconds: pass.seconds)
        tally("sync pass: read library", seconds: pass.readSeconds)
        tally("sync pass: shared set", seconds: pass.scopeSeconds)
        tally("sync pass: compare", seconds: pass.compareSeconds)
        tally("sync pass: fetch and send", seconds: pass.sendSeconds)
        let megabyte: Double = 1_048_576
        let readKind: String = pass.readWhole ? "read whole" : "\(pass.rowsReread) rows read again"
        note(String(
            format: "sync pass: %d records (%@), %d shared, %d sent, %.2f s (CPU %.2f s; read %.2f, shared set %.2f, compare %.2f, fetch and send %.2f), memory %.0f MB to %.0f MB (%+.0f, with the stand-in server's copies)",
            pass.records, readKind, pass.shared, pass.sent, pass.seconds, pass.cpuSeconds,
            pass.readSeconds, pass.scopeSeconds, pass.compareSeconds, pass.sendSeconds,
            Double(pass.footprintBefore) / megabyte, Double(pass.footprintAfter) / megabyte,
            (Double(pass.footprintAfter) - Double(pass.footprintBefore)) / megabyte
        ))
    }

    /// The thumbnails held in memory and the search index, each weighed by
    /// dropping it and asking malloc to hand the freed pages back. The store's
    /// photos and faces are weighed while a launch reads them ("memory
    /// step" notes of "open a large library").
    private static func memoryByPart() async {
        let start: UInt64 = relievedFootprint()
        ThumbnailCache.shared.dropMemoryForProbe()
        // Let views and autorelease pools let go of what they held.
        try? await Task.sleep(for: .seconds(1))
        let afterThumbnails: UInt64 = relievedFootprint()
        LibrarySearchIndex.reset()
        try? await Task.sleep(for: .seconds(1))
        let afterSearch: UInt64 = relievedFootprint()
        let megabyte: Double = 1_048_576
        note(String(
            format: "memory by part: thumbnails in memory %.0f MB (images still on screen stay held), search index %.0f MB, the rest %.0f MB (of %.0f MB)",
            (Double(start) - Double(afterThumbnails)) / megabyte,
            (Double(afterThumbnails) - Double(afterSearch)) / megabyte,
            Double(afterSearch) / megabyte,
            Double(start) / megabyte
        ))
    }

    /// The footprint once malloc has given back the pages it holds free.
    private static func relievedFootprint() -> UInt64 {
        _ = malloc_zone_pressure_relief(nil, 0)
        return footprint()
    }

    /// The footprint at a step of the launch's store read, with the change
    /// since the step before. Only in "open a large library".
    static func memoryStep(_ label: String) {
        guard let launchPhase, activePhaseToken == launchPhase.token else { return }
        let now: UInt64 = footprint()
        let before: UInt64 = lastMemoryStep ?? now
        lastMemoryStep = now
        note(String(format: "memory step: %@ %.0f MB (%+.0f)", label, Double(now) / 1_048_576, (Double(now) - Double(before)) / 1_048_576))
    }

    private static var lastMemoryStep: UInt64?
    private static var memoryWeighed = false

    /// Runs `action`, then waits until the main thread has been quiet for
    /// `quiet` seconds (and `until` holds, and — with `waitsForContent` — the
    /// page has reported its first content) or `timeout` passes.
    private static func measure(
        _ name: String,
        // A page can keep producing low-value SwiftUI graph updates while it
        // is usable (People is the current example). Keep a bounded phase so
        // one noisy page cannot prevent the rest of the report from running.
        // A timeout is still recorded in the report as evidence of that
        // page's responsiveness problem.
        timeout: TimeInterval = 45,
        quiet: TimeInterval = 1.5,
        // A page can build its content off the main thread, so the main thread
        // may be quiet before the content is there. Keep the phase open until
        // the page reports its first content (or the timeout passes).
        waitsForContent: Bool = true,
        sampleInterval: UInt32 = 2_000,
        // A long phase keeps only the samples of stretches at least this
        // long (seconds), so it can be sampled densely; 0 keeps them all.
        keepingOnlyStretchesOf threshold: Double = 0,
        _ action: () -> Void,
        until done: () -> Bool = { true },
        describe: () -> String = { "" }
    ) async {
        guard !skipped.contains(name) else { return }
        // Let the previous step's last frames pass.
        try? await Task.sleep(for: .milliseconds(300))
        stretches.removeAll()
        nextPhaseToken &+= 1
        let phase = Phase(name: name, start: CACurrentMediaTime(), footprint: footprint(), token: nextPhaseToken)
        begin(phase)
        MainThreadSampler.start(interval: sampleInterval, covering: timeout, keepingOnlyStretchesOf: threshold)
        action()
        let ending = await settle(phase, timeout: timeout, quiet: quiet, waitsForContent: waitsForContent, until: done, describe: describe)
        finish(phase, settled: ending.settled, timedOut: ending.timedOut)
    }

    /// Waits until the main thread has been quiet for `quiet` seconds (and
    /// `done` holds, and the page has reported its first content when
    /// `waitsForContent`) or `timeout` passes since the phase began.
    private static func settle(
        _ phase: Phase,
        timeout: TimeInterval,
        quiet: TimeInterval,
        waitsForContent: Bool,
        until done: () -> Bool,
        describe: () -> String
    ) async -> (settled: CFTimeInterval, timedOut: Bool) {
        var timedOut = false
        while true {
            try? await Task.sleep(for: .milliseconds(100))
            let now = CACurrentMediaTime()
            if now - phase.start > timeout {
                timedOut = true
                break
            }
            let ready = done()
            let hasContent: Bool = !waitsForContent || activeMetrics.firstContent != nil
            if ready, !hasContent {
                status.set(detail: "waiting for first content")
            } else {
                status.set(detail: ready ? "waiting for a quiet main thread" : "waiting for background work: \(describe())")
            }
            guard now - phase.start > quiet, ready, hasContent else { continue }
            // A main run loop that has not gone to sleep since it last woke
            // is busy however short its recorded stretches are: it never
            // reaches the observer that would record this one.
            if wokeAt > 0, now - wokeAt > 0.5 {
                status.set(detail: String(format: "the main run loop has not slept for %.1f s", now - wokeAt))
                continue
            }
            let recent = stretches.filter { $0.end > now - quiet }
            let busy = recent.reduce(0) { $0 + $1.length }
            if recent.allSatisfy({ $0.length < 0.05 }) && busy < quiet * 0.2 { break }
        }
        let settled = stretches.last(where: { $0.length >= 0.05 })?.end ?? phase.start
        return (settled: settled, timedOut: timedOut)
    }

    private static func finish(_ phase: Phase, settled: CFTimeInterval, timedOut: Bool) {
        let metrics = activeMetrics
        // A stretch that began before the phase (the run loop stayed awake
        // across its start) counts only from the start, so the phase before,
        // which counted it up to its own end, does not share it.
        var mine: [Stretch] = stretches.filter { $0.end >= phase.start }.map { (stretch: Stretch) -> Stretch in
            let length: CFTimeInterval = min(stretch.length, stretch.end - phase.start)
            return Stretch(end: stretch.end, length: length, withCommit: stretch.withCommit - (stretch.length - length), cost: stretch.cost)
        }
        // A stretch still open (the run loop never slept: a phase that timed
        // out while it spun) counts up to now, and is named.
        let now: CFTimeInterval = CACurrentMediaTime()
        if wokeAt > 0, now - wokeAt > 0.5 {
            // From the phase's start at the earliest: the phase before may
            // have counted the earlier part of the same stretch.
            let open: CFTimeInterval = now - max(wokeAt, phase.start)
            mine.append(Stretch(end: now, length: open, withCommit: open))
            report += String(format: "note (%@): the main run loop had not slept for %.2f s when the phase ended\n", phase.name, now - wokeAt)
        }
        let longest = mine.map(\.length).max() ?? 0
        let longestWithCommit: CFTimeInterval = mine.map(\.withCommit).max() ?? 0
        let busy = mine.reduce(0) { $0 + $1.length }
        let memory = footprint()
        report += String(
            format: "page report (%@): selection-to-shell %@, first-content %@, first-thumbnail %@, fully-settled %.2f s%@, cancellation-observed %@, longest stall %.0f ms, stalls>100ms %d, main busy %.2f s, memory %.0f MB (%+.0f), worst stretch with screen commit %.0f ms\n",
            phase.name, format(metrics.selectionToShell), format(metrics.firstContent), format(metrics.firstThumbnail),
            max(0, settled - phase.start), timedOut ? " (timed out)" : "",
            metrics.cancellationObserved ? "yes" : "no", longest * 1000,
            mine.filter { $0.length > 0.1 }.count, busy,
            Double(memory) / 1_048_576, (Double(memory) - Double(phase.footprint)) / 1_048_576,
            longestWithCommit * 1000
        )
        let tallyOrdered: [(key: String, value: Tally)] = tallies.sorted {
            (left: (key: String, value: Tally), right: (key: String, value: Tally)) -> Bool in
            if left.value.seconds != right.value.seconds { return left.value.seconds > right.value.seconds }
            if left.value.count != right.value.count { return left.value.count > right.value.count }
            return left.key < right.key
        }
        for row in tallyOrdered {
            let milliseconds: Int = Int((row.value.seconds * 1000).rounded())
            var line: String = "tally (\(phase.name)): \(row.key) x\(row.value.count), \(milliseconds) ms"
            if row.value.seconds > 0 {
                let longestMilliseconds: Int = Int((row.value.longest * 1000).rounded())
                line += ", longest \(longestMilliseconds) ms"
            }
            report += line + "\n"
        }
        tallies = [:]
        // The five longest stalls over 100 ms, longest first, each with the
        // named jobs that ran inside it: one long stall is often several
        // unrelated jobs run back to back, and removing one leaves the
        // others. Only a stall worth explaining gets a list.
        // The same rule as `stalls>100ms` above.
        let overLimit: [Stretch] = mine.filter { (stretch: Stretch) -> Bool in stretch.length > 0.1 }
        let worstFirst: [Stretch] = overLimit.sorted { (left: Stretch, right: Stretch) -> Bool in left.length > right.length }
        let worst: [Stretch] = Array(worstFirst.prefix(5))
        if !worst.isEmpty {
            report += "long stalls (the \(worst.count) longest over 100 ms; named main-thread jobs inside each, a job inside another counted in both):\n"
            for (index, stretch) in worst.enumerated() {
                let inside: String = jobsInside(start: stretch.start, end: stretch.start + stretch.withCommit)
                report += String(
                    format: "  #%d %.0f ms (with screen commit %.0f ms), %.2f s into the phase: %@\n",
                    index + 1, stretch.length * 1000, stretch.withCommit * 1000, stretch.start - phase.start,
                    inside.isEmpty ? "no named job" : inside
                )
                // What was marked just before and during it (a save seen, a
                // regroup starting): a stall with no named job is often the
                // pages answering one of these.
                if let cost = stretch.cost {
                    report += "      " + cost.line(over: stretch.length) + "\n"
                }
                let marked: String = eventsAround(start: stretch.start, end: stretch.start + stretch.withCommit)
                if !marked.isEmpty {
                    report += "      marked: " + marked + "\n"
                } else if let before = events.last(where: { (entry: (time: CFTimeInterval, name: String)) -> Bool in entry.time < stretch.start }) {
                    // Nothing marked close by: the last mark before it, however
                    // far back, so a stall that follows one late is still placed.
                    let name: String = before.name.count > 100 ? String(before.name.prefix(100)) + "…" : before.name
                    report += String(format: "      last mark before: %+.0f ms %@\n", (before.time - stretch.start) * 1000, name)
                }
            }
        }
        if phase.name.hasPrefix("after import") { report += openingTimeline(phase) }
        jobSpans = []
        let windows: [(start: Double, end: Double)] = worst.map { (stretch: Stretch) -> (start: Double, end: Double) in
            (start: stretch.start, end: stretch.start + stretch.withCommit)
        }
        report += MainThreadSampler.stopAndReport(top: 25, ownTop: 30, selfTop: 12, stalls: windows)
        let thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
        if thermal != .nominal {
            report += "note (\(phase.name)): the Mac's thermal state was \(thermalStateName(thermal)) when the phase ended\n"
        }
        status.finished(phase.name, timedOut: timedOut)
        activePhaseStart = nil
        activePhaseToken = nil
        activePhaseName = nil
        activeMetrics = Metrics()
        write()
    }

    /// The first seconds of a phase as a timeline: each marked event (from a
    /// little before the phase began), and per quarter second how long the
    /// named main-thread jobs ran, the largest first. It shows what a page's
    /// first content waited for, which totals for the whole phase cannot.
    private static func openingTimeline(_ phase: Phase, before: Double = 3, after: Double = 6, bucket: Double = 0.25) -> String {
        var rows: [(time: Double, text: String)] = []
        for entry in events {
            let offset: Double = entry.time - phase.start
            guard offset >= -before, offset <= after else { continue }
            rows.append((time: offset, text: entry.name))
        }
        let bucketCount: Int = Int((after / bucket).rounded())
        for index in 0..<bucketCount {
            let from: CFTimeInterval = phase.start + Double(index) * bucket
            let to: CFTimeInterval = from + bucket
            var overlap: [String: Double] = [:]
            for span in jobSpans where span.end > from && span.start < to {
                overlap[span.name, default: 0] += min(span.end, to) - max(span.start, from)
            }
            guard !overlap.isEmpty else { continue }
            let ranked: [(key: String, value: Double)] = overlap.sorted { (left: (key: String, value: Double), right: (key: String, value: Double)) -> Bool in
                left.value != right.value ? left.value > right.value : left.key < right.key
            }
            let parts: [String] = ranked.prefix(4).map { (entry: (key: String, value: Double)) -> String in
                String(format: "%@ %.0f", entry.key, entry.value * 1000)
            }
            rows.append((time: Double(index) * bucket, text: "[jobs, ms] " + parts.joined(separator: ", ")))
        }
        rows.sort { (left: (time: Double, text: String), right: (time: Double, text: String)) -> Bool in left.time < right.time }
        var text: String = String(format: "opening timeline (%@), %.0f s before to %.0f s after its start:\n", phase.name, before, after)
        for row in rows.prefix(400) {
            text += String(format: "  %+7.3f s  %@\n", row.time, row.text)
        }
        if rows.count > 400 { text += "  (\(rows.count - 400) more left out)\n" }
        return text
    }

    private static func begin(_ phase: Phase) {
        status.begin(phase.name)
        activePhaseStart = phase.start
        activePhaseToken = phase.token
        activePhaseName = phase.name
        activeMetrics = Metrics()
        tallies = [:]
        jobSpans = []
    }

    /// The events marked from `lead` seconds before `start` to `end`, oldest
    /// first, each with its time from `start` in ms; at most `limit`, the
    /// latest kept.
    private static func eventsAround(start: CFTimeInterval, end: CFTimeInterval, lead: Double = 0.5, limit: Int = 8) -> String {
        var found: [String] = []
        for entry in events where entry.time >= start - lead && entry.time <= end {
            let name: String = entry.name.count > 100 ? String(entry.name.prefix(100)) + "…" : entry.name
            found.append(String(format: "%+.0f ms %@", (entry.time - start) * 1000, name))
        }
        let kept: [String] = Array(found.suffix(limit))
        let dropped: Int = found.count - kept.count
        return (dropped > 0 ? "(\(dropped) earlier) " : "") + kept.joined(separator: "; ")
    }

    /// "store: apply 222 ms, search: prepare 166 ms": how long each named job
    /// ran between `start` and `end`, most first.
    private static func jobsInside(start: CFTimeInterval, end: CFTimeInterval) -> String {
        var overlap: [String: Double] = [:]
        for span in jobSpans where span.end > start && span.start < end {
            overlap[span.name, default: 0] += min(span.end, end) - max(span.start, start)
        }
        let ranked: [(key: String, value: Double)] = overlap.sorted { (left: (key: String, value: Double), right: (key: String, value: Double)) -> Bool in
            left.value != right.value ? left.value > right.value : left.key < right.key
        }
        let parts: [String] = ranked.prefix(8).map { (entry: (key: String, value: Double)) -> String in
            String(format: "%@ %.0f ms", entry.key, entry.value * 1000)
        }
        return parts.joined(separator: ", ")
    }

    /// Waits (at most two minutes) for the background place naming to stop,
    /// so a phase after it measures its own work only.
    private static func waitForPlaceNames(limit: TimeInterval = 120) async {
        let waitStarted: CFTimeInterval = CACurrentMediaTime()
        status.set(detail: "waiting for place names")
        while PlaceNameBackfillScheduler.shared.isRunning, CACurrentMediaTime() - waitStarted < limit {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let waited: CFTimeInterval = CACurrentMediaTime() - waitStarted
        if waited >= 0.5 {
            let still: String = PlaceNameBackfillScheduler.shared.isRunning ? ", still naming" : ""
            report += String(format: "note: waited %.1f s for place names%@\n", waited, still)
        }
    }

    private static func mark(_ keyPath: WritableKeyPath<Metrics, CFTimeInterval?>, token: UInt64?) {
        guard let start = activePhaseStart, token == activePhaseToken else { return }
        if activeMetrics[keyPath: keyPath] == nil {
            activeMetrics[keyPath: keyPath] = max(0, CACurrentMediaTime() - start)
        }
    }

    private static func format(_ value: CFTimeInterval?) -> String {
        guard let value else { return "not observed" }
        return String(format: "%.2f s", value)
    }

    /// A later run's report (the launch) goes at the end of the main run's
    /// `page-report.txt` too, so the summary scripts read one file. The app
    /// writes it: the UI test runner cannot write into the probe folder.
    private static func appendToPageReport() {
        guard let folder else { return }
        let url: URL = folder.appending(path: "page-report.txt")
        let earlier: String = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (earlier + "\n" + report).write(to: url, atomically: true, encoding: .utf8)
    }

    private static func write() {
        guard let folder else { return }
        try? report.write(to: folder.appending(path: "\(reportName).txt"), atomically: true, encoding: .utf8)
    }

    private static func newestPhotoID() -> String? {
        guard let context = container?.mainContext else { return nil }
        let video = MediaKind.video.rawValue
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.deletedAt == nil && $0.kindRaw != video },
            sortBy: [SortDescriptor(\.captureDate, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first?.id
    }

    /// The newest photo a memory can be written on: not deleted, not a
    /// video or a screen image, and without a memory yet, so the phase
    /// measures a first memory every run.
    private static func newestPhotoWithoutMemory() -> MediaItem? {
        guard let context = container?.mainContext else { return nil }
        let video = MediaKind.video.rawValue
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.deletedAt == nil && $0.kindRaw != video && $0.isScreenshot == false },
            sortBy: [SortDescriptor(\.captureDate, order: .reverse)]
        )
        descriptor.fetchLimit = 200
        let items: [MediaItem] = (try? context.fetch(descriptor)) ?? []
        return items.first { (item: MediaItem) -> Bool in item.memories.isEmpty }
    }

    /// Posted by "back from person photos"; the window answers it as a click
    /// on its back button.
    static let pressBack = Notification.Name("MomentsPageProbePressBack")

    /// Posted by "viewer paging"; the open viewer turns to the next photo,
    /// as the right arrow does.
    static let pageViewer = Notification.Name("MomentsPageProbePageViewer")

    /// The newest photos (not videos), newest first.
    private static func newestPhotoIDs(limit: Int) -> [String] {
        guard let context = container?.mainContext else { return [] }
        let video = MediaKind.video.rawValue
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.deletedAt == nil && $0.kindRaw != video },
            sortBy: [SortDescriptor(\.captureDate, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        let items: [MediaItem] = (try? context.fetch(descriptor)) ?? []
        return items.map { (item: MediaItem) -> String in item.id }
    }

    /// The tallest scroll view of the window: the Library's grid.
    private static func largestScrollView(in view: NSView) -> NSScrollView? {
        var best: NSScrollView? = view as? NSScrollView
        for subview in view.subviews {
            guard let found = largestScrollView(in: subview) else { continue }
            let foundHeight: CGFloat = found.documentView?.frame.height ?? 0
            let bestHeight: CGFloat = best?.documentView?.frame.height ?? -1
            if foundHeight > bestHeight { best = found }
        }
        return best
    }

    private static var probeWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { (window: NSWindow) -> Bool in window.isVisible }
    }

    private static func libraryScrollView() -> NSScrollView? {
        guard let content = probeWindow?.contentView else { return nil }
        return largestScrollView(in: content)
    }

    private static func startScroll() {
        guard let content = probeWindow?.contentView, let scroll = largestScrollView(in: content) else {
            endScroll(reason: "no scroll view on screen")
            return
        }
        scrollView = scroll
        scrollAsked = 0
        scrollIntervals = []
        scrollLastFrame = 0
        scrollStarted = CACurrentMediaTime()
        let target = ScrollTarget()
        let link: CADisplayLink = content.displayLink(target: target, selector: #selector(ScrollTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        scrollTarget = target
        scrollLink = link
    }

    fileprivate static func scrollTick() {
        let now: CFTimeInterval = CACurrentMediaTime()
        if scrollLastFrame > 0 { scrollIntervals.append(now - scrollLastFrame) }
        scrollLastFrame = now
        guard let scroll = scrollView else {
            endScroll(reason: "the scroll view went away")
            return
        }
        // A pixel scroll-wheel event, as a trackpad sends, through the scroll
        // view's own handling: SwiftUI keeps its scroll position in step with
        // that, not with a clip view moved from outside.
        if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -Int32(scrollSpeed), wheel2: 0, wheel3: 0),
           let event = NSEvent(cgEvent: wheel) {
            scroll.scrollWheel(with: event)
            scrollAsked += scrollSpeed
        }
        let clip: NSClipView = scroll.contentView
        let height: CGFloat = scroll.documentView?.frame.height ?? 0
        let maxY: CGFloat = max(0, height - clip.bounds.height)
        let y: CGFloat = clip.bounds.origin.y
        // Lazy grids grow while scrolling, so the end is checked each frame.
        if y >= maxY - 1 {
            endScroll(reason: "reached the end")
        } else if now - scrollStarted > scrollSeconds {
            endScroll(reason: "time limit")
        }
    }

    /// Stops the scroll and notes its frames: the longest, how many took
    /// over 50 ms, and how far it got.
    private static func endScroll(reason: String) {
        guard !scrollFinished else { return }
        scrollLink?.invalidate()
        scrollLink = nil
        scrollTarget = nil
        let total: CFTimeInterval = scrollIntervals.reduce(0, +)
        let longest: CFTimeInterval = scrollIntervals.max() ?? 0
        let slow: Int = scrollIntervals.filter { (interval: CFTimeInterval) -> Bool in interval > 0.05 }.count
        let offset: CGFloat = scrollView?.contentView.bounds.origin.y ?? 0
        let height: CGFloat = scrollView?.documentView?.frame.height ?? 0
        note(String(
            format: "scroll: %d frames over %.1f s (%@), longest frame %.0f ms, frames over 50 ms %d, scrolled %.0f of %.0f pt (wheel asked for %.0f), flipped %@",
            scrollIntervals.count, total, reason, longest * 1000, slow, offset, height, scrollAsked,
            scrollView?.documentView?.isFlipped == true ? "yes" : "no"
        ))
        scrollView = nil
        scrollFinished = true
    }

    private final class ScrollTarget: NSObject {
        @objc func tick(_ link: CADisplayLink) {
            MainActor.assumeIsolated { PageProbe.scrollTick() }
        }
    }

    /// The phases after "Library again" act on the Library already on
    /// screen (a person's photos, the searches, a memory). Without it they
    /// would wait for a Library that is not there, so they are left out too.
    nonisolated static func withLibraryPhases(_ skipped: Set<String>) -> Set<String> {
        guard skipped.contains("Library again") else { return skipped }
        return skipped.union(libraryOnScreenPhases)
    }

    nonisolated static let libraryOnScreenPhases: Set<String> = [
        "person photos", "back from person photos",
        "Library search", "Library search cleared",
        "Library search typing", "Library search typing cleared",
        "write a memory"
    ]

    /// Whether phase `name` runs in this probe (it was not skipped).
    private static func ran(_ name: String) -> Bool { !skipped.contains(name) }

    /// Set by the typing in "Library search typing" when its last letter is in.
    private static var typingFinished = false

    /// What the Library's search field holds (`LibraryFilterKeys.query`).
    private static func setSearch(_ text: String) {
        UserDefaults.standard.set(text, forKey: LibraryFilterKeys.query)
    }

    /// The shown person on the most photos, with those photos, the way
    /// `PersonClue.showPhotos` collects them: hidden (ignored) people are
    /// left out, and so are screen images and deleted photos.
    private static func mostPhotographedPerson() -> (id: String, name: String, photoIDs: Set<String>)? {
        guard let context = container?.mainContext,
              let people = try? context.fetch(FetchDescriptor<Person>(predicate: #Predicate { $0.hidden == false })) else { return nil }
        let excludedItems: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>(
            predicate: #Predicate { $0.isScreenshot == true || $0.deletedAt != nil }
        ))) ?? []
        let excluded: Set<String> = Set(excludedItems.map { (item: MediaItem) -> String in item.id })
        var best: (id: String, name: String, photoIDs: Set<String>)?
        for person in people {
            let personID: String? = person.id
            let faces = (try? context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID == personID }))) ?? []
            var ids = Set<String>()
            for face in faces where !excluded.contains(face.mediaID) { ids.insert(face.mediaID) }
            if ids.count > (best?.photoIDs.count ?? 0) {
                best = (id: person.id, name: person.name ?? person.id, photoIDs: ids)
            }
        }
        return best
    }

    /// Writes a new memory on `item` and saves, as the Library's memory
    /// editor does for a photo without one. Synthetic text only.
    private static func writeMemory(on item: MediaItem) {
        guard let context = container?.mainContext else { return }
        context.insert(Memory(
            text: "Synthetic probe memory",
            author: .me,
            authorAccountID: MomentsAccount.localID,
            updatedBy: MomentsAccount.localID,
            mediaItem: item
        ))
        do {
            try context.save()
        } catch {
            note("memory save failed: \(error)")
        }
    }

    private static func largestTripID() -> String? {
        guard let context = container?.mainContext, let trips = try? context.fetch(FetchDescriptor<Trip>()) else { return nil }
        return trips.max { $0.items.count < $1.items.count }?.id
    }

    /// Every 5 s: the heartbeat line, a ping to the main thread, and the main
    /// thread's stack once it has left a ping unanswered for 30 s (again at
    /// 3 minutes). Runs off the main thread, so it keeps going when the main
    /// thread is stuck.
    nonisolated private static func startHeartbeat(folder: URL) {
        let heartbeat = folder.appending(path: "page-heartbeat.txt")
        let stuck = folder.appending(path: "page-stuck-main.txt")
        let launched = CACurrentMediaTime()
        Thread.detachNewThread {
            var beat = 0
            var dumps: [Double] = []
            while true {
                beat += 1
                let now = CACurrentMediaTime()
                if status.sendPingIfIdle(now: now) {
                    DispatchQueue.main.async { status.pingAnswered() }
                }
                let state = status.snapshot(now: now)
                // Tab-separated key=value; the phase name goes last because
                // it has spaces in it.
                let line = String(
                    format: "beat=%d\tuptime=%.1f\tphases_done=%d\tphase_elapsed=%.1f\tmain_silent=%.1f\tmemory_mb=%.0f\tlast_finished=%@\tdetail=%@\tphase=%@\n",
                    beat, now - launched, state.phasesDone, state.phaseElapsed, state.mainSilent,
                    Double(footprint()) / 1_048_576, state.lastFinished, state.detail, state.phase
                )
                try? line.write(to: heartbeat, atomically: true, encoding: .utf8)
                for threshold in [30.0, 180.0] where state.mainSilent >= threshold && !dumps.contains(threshold) {
                    dumps.append(threshold)
                    var text = (try? String(contentsOf: stuck, encoding: .utf8)) ?? ""
                    text += String(format: "== main thread silent for %.0f s during \"%@\" (%.0f s into the phase)\n", state.mainSilent, state.phase, state.phaseElapsed)
                    text += MainThreadSampler.stuckStacks()
                    try? text.write(to: stuck, atomically: true, encoding: .utf8)
                }
                // Answering again re-arms the dumps for a later stall.
                if state.mainSilent < 5 { dumps.removeAll() }
                Thread.sleep(forTimeInterval: 5)
            }
        }
    }

    /// The memory macOS charges the app for (Activity Monitor's "Memory").
    nonisolated private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

/// What the heartbeat reports. The main thread updates it and the heartbeat
/// thread reads it, so every access takes the lock.
private final class PageProbeStatus: @unchecked Sendable {
    struct Snapshot {
        let phase: String
        let phaseElapsed: Double
        let phasesDone: Int
        let lastFinished: String
        let detail: String
        let mainSilent: Double
    }

    private let lock = NSLock()
    private var phase = "launch"
    private var phaseStart = CACurrentMediaTime()
    private var phasesDone = 0
    private var lastFinished = "none"
    private var detail = ""
    /// When the unanswered ping was sent; nil while none is waiting.
    private var pingSentAt: CFTimeInterval?

    func begin(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        phase = name
        phaseStart = CACurrentMediaTime()
        detail = ""
    }

    func finished(_ name: String, timedOut: Bool) {
        lock.lock(); defer { lock.unlock() }
        phasesDone += 1
        lastFinished = timedOut ? "\(name) (timed out)" : name
        phase = "between phases"
        phaseStart = CACurrentMediaTime()
        detail = ""
    }

    func set(detail: String) {
        lock.lock(); defer { lock.unlock() }
        self.detail = detail
    }

    /// True when a new ping should go out: none is waiting for an answer.
    func sendPingIfIdle(now: CFTimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pingSentAt == nil else { return false }
        pingSentAt = now
        return true
    }

    func pingAnswered() {
        lock.lock(); defer { lock.unlock() }
        pingSentAt = nil
    }

    func snapshot(now: CFTimeInterval) -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(
            phase: phase,
            phaseElapsed: now - phaseStart,
            phasesDone: phasesDone,
            lastFinished: lastFinished,
            detail: detail.replacingOccurrences(of: "\t", with: " "),
            mainSilent: pingSentAt.map { now - $0 } ?? 0
        )
    }
}
/// Apple Photos stand-in for the automatic import phase: one photo at first,
/// then new ones on request, announced as Photos announces them. All data is
/// generated; the identifiers carry the stress library's prefix, so PhotoKit
/// is never asked about them.
final class ProbeNewPhotosSource: PhotosAssetSource, @unchecked Sendable {
    private let lock = NSLock()
    private var assets: [PhotosAssetDescriptor] = []
    private var handler: (@Sendable (PhotosChangeEvent) -> Void)?

    init() {
        assets = [Self.asset(0)]
    }

    var authorizationStatus: PhotosAuthorizationStatus { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationStatus { .authorized }

    func fetchAssets(selection: PhotosImportSelection) async throws -> [PhotosAssetDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        guard case .identifiers(let identifiers) = selection else { return assets }
        let wanted = Set(identifiers)
        return assets.filter { (asset: PhotosAssetDescriptor) -> Bool in wanted.contains(asset.localIdentifier) }
    }

    func observeChanges(_ handler: @escaping @Sendable (PhotosChangeEvent) -> Void) -> any PhotosChangeObservation {
        lock.lock()
        self.handler = handler
        lock.unlock()
        return Observation()
    }

    func thumbnailData(forLocalIdentifier localIdentifier: String, targetSize: CGSize, networkAccessAllowed: Bool) async throws -> Data? {
        nil
    }

    /// `count` new photos, as iCloud brings them: one change event.
    func addNewPhotos(_ count: Int) {
        lock.lock()
        let first = assets.count
        let added = (first..<(first + count)).map { (index: Int) -> PhotosAssetDescriptor in Self.asset(index) }
        assets += added
        let handler = self.handler
        lock.unlock()
        handler?(PhotosChangeEvent(insertedLocalIdentifiers: added.map { (asset: PhotosAssetDescriptor) -> String in asset.localIdentifier }))
    }

    /// A day after the stress library's last day, a minute apart, around its
    /// home.
    private static func asset(_ index: Int) -> PhotosAssetDescriptor {
        let day = Date(timeIntervalSince1970: 1_767_225_600 + 86_400)
        let offset: Double = Double(index % 7) * 0.0004
        return PhotosAssetDescriptor(
            localIdentifier: StressLibrary.identifierPrefix + "auto-\(index)",
            creationDate: day.addingTimeInterval(Double(index) * 60),
            location: GeoPoint(latitude: 21.31 + offset, longitude: 31.73 - offset),
            mediaType: .image,
            pixelWidth: 4_032,
            pixelHeight: 3_024
        )
    }

    private final class Observation: PhotosChangeObservation {
        func invalidate() {}
    }
}

/// Files one folder import has read so far (`-MomentsUITestImportHoldFile`).
private actor ImportReadCount {
    /// Folders up to this size are never held.
    static let heldAfter = 500
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

/// What one busy stretch of the main run loop cost besides wall time: the
/// main thread's own time on a CPU (a stall the thread spent mostly off the
/// CPU was the Mac's doing: other work ran, or memory was paged in), and
/// the memory traffic meanwhile, of the app and of the whole Mac.
fileprivate struct StretchCost {
    /// Seconds the main thread ran in user code and in the kernel.
    var user: Double = 0
    var kernel: Double = 0
    /// The app's page faults and pages read from disk (all its threads).
    var faults: Int64 = 0
    var pageins: Int64 = 0
    /// The whole Mac's pages decompressed, swapped in and read from disk.
    var decompressions: UInt64 = 0
    var swapins: UInt64 = 0
    var macPageins: UInt64 = 0

    private static let host: host_t = mach_host_self()

    /// The counters now. A counter that cannot be read stays 0.
    static func now(thread: mach_port_t) -> StretchCost {
        var cost = StretchCost()
        if thread != 0 {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
            let result: kern_return_t = withUnsafeMutablePointer(to: &info) { (pointer: UnsafeMutablePointer<thread_basic_info>) -> kern_return_t in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { (raw: UnsafeMutablePointer<integer_t>) -> kern_return_t in
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), raw, &count)
                }
            }
            if result == KERN_SUCCESS {
                cost.user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
                cost.kernel = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
            }
        }
        var events = task_events_info()
        var eventsCount = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<natural_t>.size)
        let eventsResult: kern_return_t = withUnsafeMutablePointer(to: &events) { (pointer: UnsafeMutablePointer<task_events_info>) -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(eventsCount)) { (raw: UnsafeMutablePointer<integer_t>) -> kern_return_t in
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), raw, &eventsCount)
            }
        }
        if eventsResult == KERN_SUCCESS {
            cost.faults = Int64(events.faults)
            cost.pageins = Int64(events.pageins)
        }
        var vm = vm_statistics64()
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let vmResult: kern_return_t = withUnsafeMutablePointer(to: &vm) { (pointer: UnsafeMutablePointer<vm_statistics64>) -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { (raw: UnsafeMutablePointer<integer_t>) -> kern_return_t in
                host_statistics64(host, HOST_VM_INFO64, raw, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            cost.decompressions = vm.decompressions
            cost.swapins = vm.swapins
            cost.macPageins = vm.pageins
        }
        return cost
    }

    /// The counters' growth since `start`.
    func since(_ start: StretchCost) -> StretchCost {
        var delta = StretchCost()
        delta.user = max(0, user - start.user)
        delta.kernel = max(0, kernel - start.kernel)
        delta.faults = max(0, faults - start.faults)
        delta.pageins = max(0, pageins - start.pageins)
        delta.decompressions = decompressions >= start.decompressions ? decompressions - start.decompressions : 0
        delta.swapins = swapins >= start.swapins ? swapins - start.swapins : 0
        delta.macPageins = macPageins >= start.macPageins ? macPageins - start.macPageins : 0
        return delta
    }

    /// One report line for a stretch `length` seconds long.
    func line(over length: Double) -> String {
        let onCPU: Double = user + kernel
        let share: Double = length > 0 ? onCPU / length * 100 : 0
        return String(
            format: "main thread on a CPU %.0f ms of %.0f (%.0f%%; in the kernel %.0f ms); the app: %lld page faults, %lld pages read from disk; the Mac: %llu pages decompressed, %llu swapped in, %llu read from disk",
            onCPU * 1000, length * 1000, share, kernel * 1000, faults, pageins, decompressions, swapins, macPageins
        )
    }
}
#endif
