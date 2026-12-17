// high-risk: backups: runs the daily backup
import AppKit
import Foundation
import MomentsCore
import Observation

/// Runs the automatic daily backup and carries the state the Settings row
/// shows. Backups run off the main thread; there is never more than one.
@MainActor
@Observable
final class BackupController {
    /// The library being backed up. Nil in tests that use an in-memory store,
    /// so they never touch the user's folders.
    private(set) var location: LibraryLocation?
    private(set) var entries: [BackupEntry] = []
    private(set) var isRunning = false
    /// Why the last automatic backup didn't happen, until the next one works.
    private(set) var failure: String?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var wakeObservers: [NSObjectProtocol] = []

    /// How long after launch the first check waits, so it never competes
    /// with the first pages, how often it retries while today's backup is
    /// still pending, and the post-midnight margin once today's backup is done.
    static let firstCheckDelay: Duration = .seconds(90)
    static let checkInterval: Duration = .seconds(3_600)
    static let checkIntervalSeconds: TimeInterval = 3_600
    static let midnightMarginSeconds: TimeInterval = 60

    deinit {
        for observer in wakeObservers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    /// Computes how long the background loop should sleep after a check:
    /// once today's backup is confirmed done with no failure, sleep until the
    /// next local midnight (+ margin) instead of enumerating `Backups/` every
    /// hour.
    static func nextCheckDelaySeconds(
        newest: BackupEntry?,
        failed: Bool,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> TimeInterval {
        guard !failed,
              let newest,
              calendar.isDate(newest.manifest.createdAt, inSameDayAs: now) else {
            return checkIntervalSeconds
        }
        let startOfToday = calendar.startOfDay(for: now)
        guard let nextMidnight = calendar.date(byAdding: .day, value: 1, to: startOfToday) else {
            return checkIntervalSeconds
        }
        return max(midnightMarginSeconds, nextMidnight.timeIntervalSince(now) + midnightMarginSeconds)
    }

    var newest: BackupEntry? { BackupPolicy.newest(entries) }
    var isScheduled: Bool { loop != nil }

    func configure(location: LibraryLocation?) {
        self.location = location
        refresh()
    }

    /// Starts the daily check loop. Call once the store is open.
    func startSchedule() {
        guard loop == nil, location != nil else { return }
        installWakeObservers()
        loop = Task { [weak self] in
            try? await Task.sleep(for: Self.firstCheckDelay)
            while !Task.isCancelled {
                guard let self else { break }
                await self.backUpIfDue()
                let delay = Self.nextCheckDelaySeconds(newest: self.newest, failed: self.failure != nil)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func installWakeObservers() {
        guard wakeObservers.isEmpty else { return }
        let handleWake: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.location != nil, !self.isRunning else { return }
                let backedUpToday = self.failure == nil
                    && self.newest.map { Calendar.current.isDate($0.manifest.createdAt, inSameDayAs: .now) } == true
                guard !backedUpToday else { return }
                await self.backUpIfDue()
            }
        }
        wakeObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main,
                using: handleWake
            )
        )
        wakeObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main,
                using: handleWake
            )
        )
    }

    func refresh() {
        entries = location.map { BackupPolicy.sortedNewestFirst(LibraryBackup.list(location: $0)) } ?? []
    }

    func backUpIfDue() async {
        guard let location, !isRunning, !LibraryBackup.hasPendingRestore(location: location) else { return }
        isRunning = true
        let outcome: Result<URL?, Error> = await Task.detached(priority: .utility) {
            Result { try LibraryBackup.backUpDailyIfDue(location: location, defaults: .standard) }
        }.value
        isRunning = false
        switch outcome {
        case .success:
            failure = nil
        case .failure(let error):
            failure = error.localizedDescription
            MomentsLog.error(.backup, "daily-backup-failed", error: error)
        }
        refresh()
    }

    /// Makes a library backup immediately, even if today's automatic backup
    /// already ran. Returns `true` when the backup succeeded.
    @discardableResult
    func backUpNow(defaultsSuiteName: String? = nil) async -> Bool {
        guard let location, !isRunning, !LibraryBackup.hasPendingRestore(location: location) else { return false }
        isRunning = true
        let outcome: Result<URL, Error> = await Task.detached(priority: .utility) {
            let targetDefaults: UserDefaults = defaultsSuiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
            return Result { try LibraryBackup.makeBackup(.daily, location: location, defaults: targetDefaults) }
        }.value
        isRunning = false
        let succeeded: Bool
        switch outcome {
        case .success:
            failure = nil
            succeeded = true
        case .failure(let error):
            failure = error.localizedDescription
            MomentsLog.error(.backup, "manual-backup-failed", error: error)
            succeeded = false
        }
        refresh()
        return succeeded
    }

    #if DEBUG
    /// UI tests (`-MomentsUITestBackupFailure <reason>`): the row as after a
    /// backup that failed for this reason, without breaking a backup.
    func showFailureForTesting(_ reason: String) {
        failure = reason
    }
    #endif

    /// Checks the backup, remembers it for the next launch and reopens
    /// Moments, which restores it before the store opens.
    func restore(_ backupFolder: URL) throws {
        guard let location else { throw LibraryBackupError.noStore }
        try LibraryBackup.scheduleRestore(from: backupFolder, location: location)
        Self.relaunch()
    }

    /// Opens a fresh copy of the app once this one has quit.
    static func relaunch() {
        let bundlePath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The path is passed as $0, never spliced into the script.
        process.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", bundlePath]
        try? process.run()
        NSApp.terminate(nil)
    }
}
