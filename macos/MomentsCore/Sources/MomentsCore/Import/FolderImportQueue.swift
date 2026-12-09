import Foundation

/// The folder imports the person asked for, run one at a time.
///
/// A folder picked, dropped or found again while another one imports waits
/// its turn at the end of the line instead of stopping it. Each import ends
/// its own way: its photos are in (counted in the summary of the imports
/// since the line last started), the person stopped it (Resume runs that
/// one again), it could not be imported (Try Again runs that one again), or
/// it held nothing to bring in: only screenshots, which Moments doesn't
/// import, or only files it could not read. Files it could not read in a
/// folder that did bring photos in are said apart from the summary.
/// A stopped, failed or left-out import, and the files that could not be
/// read, keep their line until it is closed or the folder runs again;
/// choosing its folder again also runs it again.
///
/// Only the bookkeeping: the app runs the imports and says how each ended.
public struct FolderImportQueue<Job: Hashable & Sendable>: Sendable {
    /// One import in the line.
    public struct Entry: Identifiable, Hashable, Sendable {
        public let id: Int
        public let job: Job
        /// The folder's name, as the status line says it.
        public let name: String
    }

    /// An import that ran to the end.
    public struct Imported: Equatable, Sendable {
        public let entry: Entry
        /// Photos in Moments from it now: new ones, and ones brought back
        /// from Recently Deleted.
        public let count: Int
        /// Files whose photo was in Moments already.
        public let alreadyThere: Int
        /// The photos it brought in, for "show them".
        public let itemIDs: [String]
        /// Screenshots it left out, unless the person asked for them.
        public let screenshots: Int
        /// Those screenshots, where known: "Also Import" brings them in.
        public var screenshotFiles: [URL] = []
        /// Its photos that went into a chapter already in Moments, of the
        /// same trip (`SameTripJoin`); empty once undone.
        public internal(set) var joined: [SameTripJoin.Joined]
    }

    /// An import that ran to its end with nothing to bring in: its files
    /// are only screenshots, or files Moments could not read (not photos,
    /// or damaged), or both.
    public struct LeftOut: Identifiable, Equatable, Sendable {
        public let entry: Entry
        public let screenshots: Int
        public let unreadable: [URL]
        /// The screenshots, where known: "Also Import" brings them in.
        public var screenshotFiles: [URL] = []
        public var id: Int { entry.id }
    }

    /// Files an import that brought photos in could not read.
    public struct Unreadable: Equatable, Sendable {
        public let entry: Entry
        public let files: [URL]
    }

    /// An import the person stopped. Nothing of it is in Moments yet.
    public struct Stopped: Identifiable, Equatable, Sendable {
        public let entry: Entry
        /// How many of its files were read, and how many there are, when it
        /// stopped while reading them; `nil` when it stopped before or after.
        public let read: Int?
        public let total: Int?
        public var id: Int { entry.id }
    }

    /// An import that could not be done, or files dropped that are nothing
    /// to import (no entry: nothing to try again).
    public struct Failed: Identifiable, Equatable, Sendable {
        public let id: Int
        public let entry: Entry?
        public let reason: String
    }

    /// The import running now.
    public private(set) var running: Entry?
    /// Imports waiting their turn, first in line first.
    public private(set) var waiting: [Entry] = []
    /// Imports that ran to the end since the line last started.
    public private(set) var imported: [Imported] = []
    /// Imports the person stopped, oldest first.
    public private(set) var stopped: [Stopped] = []
    /// Imports that could not be done, oldest first.
    public private(set) var failed: [Failed] = []
    /// Imports that held nothing to bring in, oldest first.
    public private(set) var leftOut: [LeftOut] = []
    /// Files imports that brought photos in could not read, oldest first,
    /// until the person closes their line.
    public private(set) var unreadable: [Unreadable] = []
    private var nextID = 1

    public init() {}

    public var isRunning: Bool { running != nil }

    /// Nothing runs and nothing waits.
    public var isIdle: Bool { running == nil && waiting.isEmpty }

    /// Photos the imports since the line last started brought in.
    public var importedCount: Int { imported.reduce(0) { $0 + $1.count } }

    /// Files those imports found already in Moments.
    public var alreadyThereCount: Int { imported.reduce(0) { $0 + $1.alreadyThere } }

    /// Screenshots those imports left out.
    public var screenshotCount: Int { imported.reduce(0) { $0 + $1.screenshots } }

    /// The screenshots those imports left out, by the import that found
    /// them, for "Also Import".
    public var leftOutScreenshots: [(entry: Entry, files: [URL])] {
        imported.compactMap { (done: Imported) -> (entry: Entry, files: [URL])? in
            done.screenshotFiles.isEmpty ? nil : (done.entry, done.screenshotFiles)
        }
    }

    /// Files imports that brought photos in could not read.
    public var unreadableFiles: [URL] { unreadable.flatMap(\.files) }

    /// Photos those imports put into chapters already in Moments.
    public var joined: [SameTripJoin.Joined] { imported.flatMap(\.joined) }

    /// Adds imports at the end of the line and returns the one to start now:
    /// `nil` while one is running (the new ones wait) or when nothing was
    /// added. An import already running or waiting is not added twice; one
    /// that was stopped or failed leaves its line and runs again. When the
    /// line starts again, the summary of the last imports goes.
    public mutating func add(_ jobs: [(job: Job, name: String)]) -> Entry? {
        let wasIdle = isIdle
        for (job, name) in jobs {
            guard running?.job != job, !waiting.contains(where: { $0.job == job }) else { continue }
            stopped.removeAll { $0.entry.job == job }
            failed.removeAll { $0.entry?.job == job }
            leftOut.removeAll { $0.entry.job == job }
            unreadable.removeAll { $0.entry.job == job }
            waiting.append(Entry(id: takeID(), job: job, name: name))
        }
        if wasIdle, !waiting.isEmpty { imported = [] }
        return startNext()
    }

    /// The running import ran to its end: its photos are in, some maybe in
    /// chapters already there (`joined`), and `screenshots` and the
    /// `unreadable` files were left out. One that found nothing but those
    /// has a line of its own instead of a place in the summary. Returns the
    /// next one to start.
    public mutating func finish(
        count: Int,
        alreadyThere: Int,
        itemIDs: [String],
        screenshots: Int = 0,
        screenshotFiles: [URL] = [],
        unreadable files: [URL] = [],
        joined: [SameTripJoin.Joined] = []
    ) -> Entry? {
        guard let entry = running else { return nil }
        if count == 0, alreadyThere == 0, screenshots > 0 || !files.isEmpty {
            leftOut.append(LeftOut(entry: entry, screenshots: screenshots, unreadable: files, screenshotFiles: screenshotFiles))
        } else {
            imported.append(Imported(
                entry: entry,
                count: count,
                alreadyThere: alreadyThere,
                itemIDs: itemIDs,
                screenshots: screenshots,
                screenshotFiles: screenshotFiles,
                joined: joined
            ))
            if !files.isEmpty { unreadable.append(Unreadable(entry: entry, files: files)) }
        }
        running = nil
        return startNext()
    }

    /// The person stopped the running import; the ones waiting go on.
    /// Returns the next one to start.
    public mutating func stop(read: Int?, total: Int?) -> Entry? {
        guard let entry = running else { return nil }
        stopped.append(Stopped(entry: entry, read: read, total: total))
        running = nil
        return startNext()
    }

    /// The running import could not be done; the ones waiting go on.
    /// Returns the next one to start.
    public mutating func fail(reason: String) -> Entry? {
        guard let entry = running else { return nil }
        failed.append(Failed(id: entry.id, entry: entry, reason: reason))
        running = nil
        return startNext()
    }

    /// Says a problem that is no import to run again, as when only files
    /// Moments can't import were dropped.
    public mutating func note(_ reason: String) {
        failed.append(Failed(id: takeID(), entry: nil, reason: reason))
    }

    /// Runs a stopped import again. Returns it when it starts now; while
    /// another one runs it waits at the end of the line.
    public mutating func resume(_ id: Int) -> Entry? {
        guard let stop = stopped.first(where: { $0.id == id }) else { return nil }
        return add([(stop.entry.job, stop.entry.name)])
    }

    /// Runs a failed import again, like `resume(_:)`.
    public mutating func retry(_ id: Int) -> Entry? {
        guard let failure = failed.first(where: { $0.id == id }), let entry = failure.entry else { return nil }
        return add([(entry.job, entry.name)])
    }

    /// Runs every stopped and failed import again, in the order they ended.
    public mutating func resumeAll() -> Entry? {
        let again: [Entry] = (stopped.map(\.entry) + failed.compactMap(\.entry)).sorted { $0.id < $1.id }
        return add(again.map { ($0.job, $0.name) })
    }

    /// Closes a stopped import's line: it is not run again.
    public mutating func dismissStopped(_ id: Int) {
        stopped.removeAll { $0.id == id }
    }

    /// Closes a problem's line.
    public mutating func dismissFailed(_ id: Int) {
        failed.removeAll { $0.id == id }
    }

    /// Closes the line of an import that held nothing to bring in.
    public mutating func dismissLeftOut(_ id: Int) {
        leftOut.removeAll { $0.id == id }
    }

    /// Closes the line of the files that could not be read.
    public mutating func dismissUnreadable() {
        unreadable = []
    }

    /// Forgets the summary of the last imports, once it has been shown.
    public mutating func dismissSummary() {
        imported = []
    }

    /// The photos those imports put into chapters already there are back in
    /// chapters of their own: the summary no longer says they joined.
    public mutating func forgetJoins() {
        for index in imported.indices { imported[index].joined = [] }
    }

    private mutating func startNext() -> Entry? {
        guard running == nil, !waiting.isEmpty else { return nil }
        let next = waiting.removeFirst()
        running = next
        return next
    }

    private mutating func takeID() -> Int {
        defer { nextID += 1 }
        return nextID
    }
}
