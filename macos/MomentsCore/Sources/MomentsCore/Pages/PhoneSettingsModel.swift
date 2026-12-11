import Foundation

/// What the iPhone Settings screen shows, worked out without the store or
/// SwiftUI so both the page and Linux tests share one rule (mock-up A7).
public enum PhoneSettingsRule {
    /// Who the first row of "Recording together with" introduces.
    public enum PartnerHeading: Equatable, Sendable {
        /// Both people are on the share, or joining is under way; `name` is
        /// the partner's saved name when one is set, nil for the default label.
        case partner(name: String?)
        /// An invitation was sent and the other person has not accepted yet.
        case invitationSent
        /// Signed in to iCloud, nothing shared yet.
        case noSharedChapters
        /// Signed out of iCloud.
        case signInToICloud
        /// This build has no iCloud container (unsigned test build).
        case unavailableInThisBuild
        /// Still asking iCloud how the account stands.
        case checking
    }

    /// The second line under the partner heading.
    public enum PartnerSubtitle: Equatable, Sendable {
        case sharedChapters(Int)
        case joining
        case none
    }

    /// The small pill on the right of the partner row.
    public enum PartnerBadge: Equatable, Sendable {
        case joined
        case waiting
        case none
    }

    /// How the "Sync" row reads, in priority order: problems first, then
    /// active transfer, then up to date.
    public enum SyncStatus: Equatable, Sendable {
        /// iCloud refuses saves for lack of space (same wording as the Mac).
        case storageFull
        /// iCloud holds data in a newer format than this build reads.
        case updateNeeded
        /// No network; `unsent` changes wait on this iPhone.
        case offline(unsent: Int)
        /// The last sync pass reported an error message.
        case error(String)
        /// A first download or large batch is coming down.
        case syncing(remaining: Int)
        /// Local edits are queued to upload.
        case waitingToSend(Int)
        /// Everything is in step; `lastSync` is nil when the time of the
        /// last pass has not been reported yet.
        case upToDate(Date?)
        /// No sync has completed yet and no chapters are on the device.
        case waitingForFirstSync
    }

    /// Everything the Settings page renders for its sharing, sync and version
    /// rows.
    public struct Presentation: Equatable, Sendable {
        public var partnerHeading: PartnerHeading
        public var partnerSubtitle: PartnerSubtitle
        public var partnerBadge: PartnerBadge
        public var showsSyncRow: Bool
        public var syncStatus: SyncStatus
        public var syncIsProblem: Bool
        public var canSyncNow: Bool
        public var isSyncingNow: Bool
        public var versionText: String

        public init(
            partnerHeading: PartnerHeading,
            partnerSubtitle: PartnerSubtitle,
            partnerBadge: PartnerBadge,
            showsSyncRow: Bool,
            syncStatus: SyncStatus,
            syncIsProblem: Bool,
            canSyncNow: Bool = false,
            isSyncingNow: Bool = false,
            versionText: String
        ) {
            self.partnerHeading = partnerHeading
            self.partnerSubtitle = partnerSubtitle
            self.partnerBadge = partnerBadge
            self.showsSyncRow = showsSyncRow
            self.syncStatus = syncStatus
            self.syncIsProblem = syncIsProblem
            self.canSyncNow = canSyncNow
            self.isSyncingNow = isSyncingNow
            self.versionText = versionText
        }
    }

    /// Inputs collected from the environment (`PhoneStatus`, `ChapterShelf`,
    /// app bundle) for Settings.
    public struct Inputs: Equatable, Sendable {
        public var facts: SyncStatusFacts
        public var sharedChapterCount: Int
        public var partnerName: String?
        public var lastSync: Date?
        public var storageFull: Bool
        public var syncError: String?
        public var isSyncing: Bool
        public var ownZoneActive: Bool
        public var totalChapterCount: Int?
        public var appVersion: String
        public var buildNumber: String

        public init(
            facts: SyncStatusFacts,
            sharedChapterCount: Int,
            partnerName: String? = nil,
            lastSync: Date? = nil,
            storageFull: Bool = false,
            syncError: String? = nil,
            isSyncing: Bool = false,
            ownZoneActive: Bool = false,
            totalChapterCount: Int? = nil,
            appVersion: String = "0",
            buildNumber: String = "0"
        ) {
            self.facts = facts
            self.sharedChapterCount = sharedChapterCount
            self.partnerName = partnerName
            self.lastSync = lastSync
            self.storageFull = storageFull
            self.syncError = syncError
            self.isSyncing = isSyncing
            self.ownZoneActive = ownZoneActive
            self.totalChapterCount = totalChapterCount
            self.appVersion = appVersion
            self.buildNumber = buildNumber
        }
    }

    public static func presentation(_ inputs: Inputs) -> Presentation {
        let count: Int = max(0, inputs.sharedChapterCount)
        let trimmedName: String? = inputs.partnerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName: String? = (trimmedName?.isEmpty == false) ? trimmedName : nil

        let heading: PartnerHeading
        let subtitle: PartnerSubtitle
        let badge: PartnerBadge
        let showsSyncRow: Bool

        switch inputs.facts.account {
        case .checking:
            heading = .checking
            subtitle = .none
            badge = .none
            showsSyncRow = false
        case .unavailableInThisBuild:
            heading = .unavailableInThisBuild
            subtitle = .none
            badge = .none
            showsSyncRow = false
        case .signedOut:
            heading = .signInToICloud
            subtitle = .none
            badge = .none
            showsSyncRow = false
        case .signedIn:
            switch inputs.facts.sharing {
            case .none:
                heading = .noSharedChapters
                subtitle = .none
                badge = .none
                showsSyncRow = inputs.ownZoneActive
            case .invited:
                heading = .invitationSent
                subtitle = count > 0 ? .sharedChapters(count) : .none
                badge = .waiting
                showsSyncRow = true
            case .joining:
                heading = .partner(name: cleanName)
                subtitle = .joining
                badge = .waiting
                showsSyncRow = true
            case .joined:
                heading = .partner(name: cleanName)
                subtitle = .sharedChapters(count)
                badge = .joined
                showsSyncRow = true
            }
        }

        let syncStatus: SyncStatus = resolveSyncStatus(inputs, sharedChapterCount: count)
        let syncIsProblem: Bool
        switch syncStatus {
        case .storageFull, .updateNeeded, .offline, .error:
            syncIsProblem = true
        case .syncing, .waitingToSend, .upToDate, .waitingForFirstSync:
            syncIsProblem = false
        }
        let isSyncingNow: Bool
        if case .syncing = syncStatus {
            isSyncingNow = true
        } else {
            isSyncingNow = inputs.isSyncing
        }
        let canSyncNow: Bool
        if !showsSyncRow || isSyncingNow || !inputs.facts.isOnline {
            canSyncNow = false
        } else {
            switch syncStatus {
            case .updateNeeded, .offline, .syncing:
                canSyncNow = false
            case .storageFull, .error, .waitingToSend, .upToDate, .waitingForFirstSync:
                canSyncNow = true
            }
        }

        return Presentation(
            partnerHeading: heading,
            partnerSubtitle: subtitle,
            partnerBadge: badge,
            showsSyncRow: showsSyncRow,
            syncStatus: syncStatus,
            syncIsProblem: syncIsProblem,
            canSyncNow: canSyncNow,
            isSyncingNow: isSyncingNow,
            versionText: versionDisplay(marketing: inputs.appVersion, build: inputs.buildNumber)
        )
    }

    /// Formats the marketing version and build number shown on the Version row:
    /// "1.0 (12)".
    public static func versionDisplay(marketing: String, build: String) -> String {
        let cleanMarketing: String = DiagnosticsReport.version(marketing)
        let cleanBuild: String = DiagnosticsReport.version(build)
        return "\(cleanMarketing) (\(cleanBuild))"
    }

    /// Translates the iPhone's sync status facts into the core diagnostics
    /// snapshot (`SyncDiagnostics`) so iPhone diagnostics carry only states,
    /// counts, timestamps and error codes — never names, memories or paths.
    public static func syncDiagnostics(
        facts: SyncStatusFacts,
        sharedChapterCount: Int,
        isOwner: Bool = false,
        lastSync: Date? = nil,
        isSyncing: Bool = false,
        lastSyncError: String? = nil,
        lastSharingError: String? = nil,
        ownSync: SyncDiagnostics.OwnZone? = nil
    ) -> SyncDiagnostics {
        let state: SyncDiagnostics.State
        let partnerJoined: Bool
        let reportedChapters: Int?

        switch facts.account {
        case .unavailableInThisBuild:
            state = .unavailable
            partnerJoined = false
            reportedChapters = nil
        case .checking:
            state = .checking
            partnerJoined = false
            reportedChapters = nil
        case .signedOut:
            state = .signedOut
            partnerJoined = false
            reportedChapters = nil
        case .signedIn:
            switch facts.sharing {
            case .none:
                state = .notShared
                partnerJoined = false
                reportedChapters = nil
            case .invited:
                state = .invited
                partnerJoined = false
                reportedChapters = max(0, sharedChapterCount)
            case .joining:
                state = .sharedPartner
                partnerJoined = false
                reportedChapters = max(0, sharedChapterCount)
            case .joined:
                state = isOwner ? .sharedOwner : .sharedPartner
                partnerJoined = true
                reportedChapters = max(0, sharedChapterCount)
            }
        }

        let activelySyncing: Bool = isSyncing || (facts.incoming ?? 0) > 0
        return SyncDiagnostics(
            state: state,
            sharedChapters: reportedChapters,
            partnerJoined: partnerJoined,
            changesWaiting: max(0, facts.unsent),
            isSyncing: activelySyncing,
            lastSync: lastSync,
            lastSyncError: lastSyncError,
            lastSharingError: lastSharingError,
            ownSync: ownSync
        )
    }

    /// Builds upload metadata (`DiagnosticsUpload.Details`) from a report and
    /// OS version string, matching the Mac's upload format.
    public static func uploadDetails(
        for report: DiagnosticsReport,
        osVersion: String
    ) -> DiagnosticsUpload.Details {
        DiagnosticsUpload.Details(
            appVersion: versionDisplay(marketing: report.appVersion, build: report.buildNumber),
            platform: "\(report.systemName) \(DiagnosticsReport.version(osVersion)) · \(report.architecture)",
            language: report.language ?? "en"
        )
    }

    /// Resolves the active app language identifier (preferring
    /// `Bundle.main.preferredLocalizations`, then a fallback locale code) into
    /// its own autonym (`"简体中文"`, `"English"`, `"Deutsch"`, …).
    public static func appLanguageDisplayName(
        preferredLocalizations: [String],
        fallbackIdentifier: String? = nil
    ) -> String {
        let candidate: String = preferredLocalizations
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty && $0.caseInsensitiveCompare("Base") != .orderedSame })
            ?? fallbackIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "en"
        return languageAutonym(for: candidate)
    }

    /// Returns the localized autonym for a BCP-47 language identifier.
    public static func languageAutonym(for identifier: String) -> String {
        let trimmed: String = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "English" }
        let normalized: String = trimmed.replacingOccurrences(of: "_", with: "-").lowercased()
        if normalized == "zh"
            || normalized == "zh-hans"
            || normalized.hasPrefix("zh-hans-")
            || normalized == "zh-cn"
            || normalized == "zh-sg"
        {
            return "简体中文"
        }
        if normalized == "zh-hant"
            || normalized.hasPrefix("zh-hant-")
            || normalized == "zh-tw"
            || normalized == "zh-hk"
            || normalized == "zh-mo"
        {
            return "繁體中文"
        }
        if normalized == "en" || normalized.hasPrefix("en-") {
            return "English"
        }
        if normalized == "de" || normalized.hasPrefix("de-") {
            return "Deutsch"
        }
        let locale = Locale(identifier: trimmed)
        let primaryCode: String = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if let localized = locale.localizedString(forLanguageCode: primaryCode), !localized.isEmpty {
            return localized.prefix(1).uppercased(with: locale) + localized.dropFirst()
        }
        return "English"
    }

    private static func resolveSyncStatus(_ inputs: Inputs, sharedChapterCount: Int) -> SyncStatus {
        if inputs.storageFull {
            return .storageFull
        }
        if inputs.facts.needsUpdate {
            return .updateNeeded
        }
        if !inputs.facts.isOnline {
            return .offline(unsent: max(0, inputs.facts.unsent))
        }
        if let error = inputs.syncError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            return .error(error)
        }
        if let incoming = inputs.facts.incoming, incoming > 0 {
            return .syncing(remaining: incoming)
        }
        if inputs.facts.unsent > 0 {
            return .waitingToSend(inputs.facts.unsent)
        }
        if let lastSync = inputs.lastSync {
            return .upToDate(lastSync)
        }
        if inputs.facts.sharing == .joined && sharedChapterCount > 0 {
            return .upToDate(nil)
        }
        if inputs.ownZoneActive && max(0, inputs.totalChapterCount ?? sharedChapterCount) > 0 {
            return .upToDate(nil)
        }
        return .waitingForFirstSync
    }
}

/// Measures the local disk footprint of Moments' iCloud sync cache
/// (`SharedPreviews/` and `Sync/` beside the library store) and formats it for
/// the calm reassurance caption shown in Mac and iPhone Sharing Settings
/// (Item 85 C-14).
public enum CloudSyncFootprint {
    public static let directoryNames: [String] = ["SharedPreviews", "Sync"]

    /// Returns the `SharedPreviews` and `Sync` folders beside `storeFolder`.
    public static func directories(in storeFolder: URL) -> [URL] {
        directoryNames.map { name in
            storeFolder.appendingPathComponent(name, isDirectory: true)
        }
    }

    /// Sums regular file sizes across the given directories. Missing
    /// directories contribute zero bytes.
    public static func totalBytes(in directories: [URL], fileManager: FileManager = .default) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        let keySet = Set(keys)
        var total: Int64 = 0
        for directory in directories {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                continue
            }
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsPackageDescendants]
            ) else {
                continue
            }
            while let entry = enumerator.nextObject() as? URL {
                guard let values = try? entry.resourceValues(forKeys: keySet),
                      values.isRegularFile == true,
                      let size = values.fileSize,
                      size > 0
                else {
                    continue
                }
                total += Int64(size)
            }
        }
        return total
    }

    /// Measures `SharedPreviews` + `Sync` bytes under `storeFolder`.
    public static func totalBytes(storeFolder: URL, fileManager: FileManager = .default) -> Int64 {
        totalBytes(in: directories(in: storeFolder), fileManager: fileManager)
    }

    /// Formats a byte count using Apple's `.file` count style.
    public static func formattedSize(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
