// high-risk: sharing: the sharing lab's hooks, which drive the whole sharing flow in a debug build
#if DEBUG
import CloudKit
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import OSLog
import Security
import SwiftData
import UniformTypeIdentifiers

/// The sharing lab (docs/sharing-lab.md): a debug build started with
/// `-MomentsSharingLab <folder>` takes commands from a script through that
/// folder (`SharingLabMailbox`), so two macOS users set aside for the lab,
/// each signed in to one Apple Account, run the whole sharing flow with
/// nobody at either one. Only debug builds have it; it starts only in a user
/// set aside for it (or a virtual Mac) and never in a build signed for
/// CloudKit's production environment, and only a development-signed build
/// lets it touch iCloud.
enum SharingLab {
    static let argument = "-MomentsSharingLab"

    /// The mailbox folder from the launch arguments, if this is a lab run.
    static var folder: URL? {
        folder(arguments: ProcessInfo.processInfo.arguments)
    }

    static func folder(arguments: [String]) -> URL? {
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count else { return nil }
        let path = arguments[index + 1]
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static var isEnabled: Bool { folder != nil }

    /// Which CloudKit environment this build's signature points at:
    /// "development", "production", or "none" for an unsigned build.
    static var cloudEnvironment: String {
        Self.cloudEnvironment(entitlement: { (key: String) -> Any? in
            guard let task = SecTaskCreateFromSelf(nil) else { return nil }
            return SecTaskCopyValueForEntitlement(task, key as CFString, nil)
        })
    }

    static func cloudEnvironment(entitlement: (String) -> Any?) -> String {
        let explicit = entitlement("com.apple.developer.icloud-container-environment")
        if let value = (explicit as? String) ?? (explicit as? [String])?.first {
            return value.lowercased()
        }
        guard entitlement("com.apple.developer.icloud-container-identifiers") != nil else { return "none" }
        // Without the key, a development-signed build uses development and
        // a distribution-signed one (production push) uses production.
        return (entitlement("com.apple.developer.aps-environment") as? String)?.lowercased() == "production"
            ? "production" : "development"
    }

    /// Whether this Mac is a virtual machine.
    static var isVirtualMachine: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
    }

    /// The mark the lab's helper leaves in a macOS user set aside for the
    /// lab (scripts/sharing_lab_helper.sh install).
    static var labUserMark: URL {
        URL.applicationSupportDirectory.appending(path: "Moments Sharing Lab/lab-user")
    }

    static var isLabUser: Bool {
        FileManager.default.fileExists(atPath: labUserMark.path)
    }

    /// The login agent the helper installs in each test user.
    static let helperLabel = "com.momentsphotomemory.sharing-lab-helper"

    /// A helper installed before helpers updated themselves keeps its old
    /// code until it restarts, and nobody is in its user to restart it. It
    /// can still start this build, so the script asks for a restart through
    /// the mailbox (`restart-helper`) and has it start the build; launchd
    /// then starts the helper that is in the shared folder now. Only in a
    /// user set aside for the lab, and only for this agent.
    static func restartHelperIfAsked(
        folder: URL? = SharingLab.folder,
        isLabUser: Bool = SharingLab.isLabUser,
        run: (String, [String]) -> Void = { (path: String, arguments: [String]) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            try? process.run()
        }
    ) {
        guard let folder, isLabUser else { return }
        let marker = folder.appending(path: "restart-helper")
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        try? FileManager.default.removeItem(at: marker)
        run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(helperLabel)"])
    }

    /// Why the lab must not start here, or nil. It writes synthetic trips
    /// into the library, and a debug build shares the release build's
    /// library folder, so it runs only in a macOS user set aside for it (or
    /// a virtual Mac), never in someone's own user, and never in a build
    /// that reaches the production environment.
    static func refusal(environment: String, isSetAside: Bool) -> String? {
        if environment == "production" { return "this build uses CloudKit's production environment" }
        if !isSetAside { return "the lab runs only in a macOS user set aside for it (see docs/sharing-lab.md)" }
        return nil
    }
}

/// Carries out the lab's commands on this Mac, as a person would through
/// the Sharing page and the Library: the same `SharingController`, the same
/// store, the same sync engine. Writes go through the main context like the
/// app's own, so the controller sees them as edits and syncs them.
@MainActor
final class SharingLabRemote {
    private static var current: SharingLabRemote?

    private let mailbox: SharingLabMailbox
    private let sharing: SharingController
    private let container: ModelContainer
    /// Where seeded photos' files go: on the lab Mac, next to (not inside)
    /// the app's library folder; a temporary folder in tests.
    private let originals: URL
    /// Where the partner's previews are; a temporary folder in tests.
    private let previews: SharedPreviewFiles?
    /// The CloudKit environment of this build; tests set it.
    private let environment: () -> String
    /// The library the `backup` and `restoreBackup` steps work on: the
    /// app's own on the lab Mac, a temporary folder in tests.
    private let library: LibraryLocation?
    private var loop: Task<Void, Never>?
    /// Keeps the Mac awake and the app out of App Nap while the lab runs:
    /// its user is in the background, where macOS would otherwise slow it.
    private var activity: NSObjectProtocol?

    static func startIfRequested(sharing: SharingController, container: ModelContainer) {
        guard current == nil, let folder = SharingLab.folder else { return }
        let mailbox = SharingLabMailbox(folder: folder)
        let setAside = SharingLab.isLabUser || SharingLab.isVirtualMachine
        if let why = SharingLab.refusal(environment: SharingLab.cloudEnvironment, isSetAside: setAside) {
            // The script reads this instead of waiting for a hello.
            try? mailbox.sayHello(["refused": .string(why)])
            FileHandle.standardError.write(Data("Sharing lab not started: \(why)\n".utf8))
            return
        }
        let originals = URL.applicationSupportDirectory.appending(path: "Moments Sharing Lab/originals", directoryHint: .isDirectory)
        let remote = SharingLabRemote(
            mailbox: mailbox, sharing: sharing, container: container, originals: originals,
            previews: SharedPreviewFiles.standard, environment: { SharingLab.cloudEnvironment },
            library: try? LibraryLocation.live()
        )
        current = remote
        remote.start()
    }

    init(
        mailbox: SharingLabMailbox,
        sharing: SharingController,
        container: ModelContainer,
        originals: URL,
        previews: SharedPreviewFiles?,
        environment: @escaping () -> String,
        library: LibraryLocation? = nil
    ) {
        self.mailbox = mailbox
        self.sharing = sharing
        self.container = container
        self.originals = originals
        self.previews = previews
        self.environment = environment
        self.library = library
    }

    private func start() {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Moments sharing lab"
        )
        loop = Task { [weak self] in
            // iCloud answers the controller's first look within moments;
            // the script waits for hello before its first command.
            try? await Task.sleep(for: .seconds(1))
            if let self { try? self.mailbox.sayHello(self.status()) }
            while !Task.isCancelled {
                guard let self else { return }
                await self.mailbox.process { (command: SharingLabCommand) -> [String: SharingLabValue] in
                    try await self.perform(command)
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    func perform(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        switch command.op {
        case "ping":
            return status()
        case "seed":
            return try seed(command)
        case "snapshot":
            return snapshot()
        case "writeMemory":
            try writeMemory(photoID: command.argument("photo"), text: command.argument("text"))
            return snapshot()
        case "renameTrip":
            try renameTrip(command.argument("trip"), to: command.argument("name"))
            return snapshot()
        case "shareTrip", "unshareTrip":
            try requireDevelopment()
            let tripID = try command.argument("trip")
            let wanted = command.op == "shareTrip"
            sharing.setTrip(tripID, shared: wanted)
            // Only the owner shares trips; anywhere else nothing changes.
            guard sharing.isShared(tripID: tripID) == wanted else {
                throw SharingLabError.refused("\(command.op) changed nothing (phase \(Self.phaseName(sharing.phase)))")
            }
            return status()
        case "invite":
            try requireDevelopment()
            let list = try command.argument("trips")
            let trips = Set(list.split(separator: ",").map { (part: Substring) -> String in String(part) })
            let url = try await sharing.labInvite(account: command.argument("account"), tripIDs: trips)
            var result = status()
            result["url"] = .string(url.absoluteString)
            return result
        case "accept":
            try requireDevelopment()
            let link = try command.argument("url")
            guard let url = URL(string: link) else { throw SharingLabError.refused("not a link") }
            try await sharing.labAccept(url: url)
            return status()
        case "sync", "pass":
            try requireDevelopment()
            await sharing.labSyncNow(pressingSyncNow: command.op == "sync")
            return status()
        case "stopSharing":
            try requireDevelopment()
            await sharing.stopSharing()
            return status()
        case "leave":
            // sendFirst true is "Sync first, then leave"; without it, Leave
            // as when nothing is waiting, or "Leave anyway".
            try requireDevelopment()
            let sendFirst = (try? command.argument("sendFirst")) ?? "false"
            guard sendFirst == "true" || sendFirst == "false" else {
                throw SharingLabError.refused("sendFirst is true or false, not \(sendFirst)")
            }
            await sharing.leave(sendingFirst: sendFirst == "true")
            return status()
        case "leavePrompt":
            // What pressing Leave asks about: the changes not sent yet.
            try requireDevelopment()
            var result = status()
            result["unsent"] = .int(await sharing.unsentChanges())
            return result
        case "pretendOffline":
            try requireDevelopment()
            let offline = try command.argument("offline")
            guard offline == "true" || offline == "false" else {
                throw SharingLabError.refused("offline is true or false, not \(offline)")
            }
            try await sharing.labPretendOffline(offline == "true")
            return status()
        case "refuseExit":
            // iCloud refuses the next try to leave or end the share, as
            // when it is busy, while syncing goes on as usual.
            try requireDevelopment()
            try sharing.labRefuseNextExit()
            return status()
        case "wipeCloud":
            try requireDevelopment()
            try await sharing.labWipeCloud()
            return status()
        case "pretendStorageFull":
            try requireDevelopment()
            let full = try command.argument("full")
            guard full == "true" || full == "false" else {
                throw SharingLabError.refused("full is true or false, not \(full)")
            }
            try await sharing.labPretendStorageFull(full == "true")
            return status()
        case "retryStorage":
            try requireDevelopment()
            try await sharing.labRetryStorage()
            return status()
        case "pretendBusy":
            try requireDevelopment()
            let busy = try command.argument("busy")
            guard busy == "true" || busy == "false" else {
                throw SharingLabError.refused("busy is true or false, not \(busy)")
            }
            try await sharing.labPretendBusy(busy == "true")
            return status()
        case "pretendAccount":
            try requireDevelopment()
            let state = try command.argument("state")
            guard state == "signedOut" || state == "real" else {
                throw SharingLabError.refused("state is signedOut or real, not \(state)")
            }
            await sharing.labPretendAccount(signedOut: state == "signedOut")
            return status()
        case "resetLocalShareSettings":
            try requireDevelopment()
            let removeReceived = (try? command.argument("removeReceived")) ?? "false"
            guard removeReceived == "true" || removeReceived == "false" else {
                throw SharingLabError.refused("removeReceived is true or false, not \(removeReceived)")
            }
            try await sharing.labResetLocalShareSettings(removeReceived: removeReceived == "true")
            return status()
        case "pretendNewerFormat":
            try requireDevelopment()
            let formatText = (try? command.argument("format")) ?? "2"
            guard let format = Int(formatText), format >= SyncFormat.current else {
                throw SharingLabError.refused("format must be an integer >= \(SyncFormat.current), not \(formatText)")
            }
            try await sharing.labPretendNewerFormat(format: format)
            return status()
        case "stampUnknownField":
            try requireDevelopment()
            let tripID = try command.argument("trip")
            let field = try Self.validateUnknownField(command.args["field"] ?? Self.defaultUnknownField)
            let value = try command.argument("value")
            let tag = try await sharing.labStampUnknownField(tripID: tripID, field: field, value: value)
            var result = status()
            result["field"] = .string(field)
            result["value"] = .string(value)
            result["changeTag"] = .optional(tag)
            return result
        case "readUnknownField":
            try requireDevelopment()
            let tripID = try command.argument("trip")
            let field = try Self.validateUnknownField(command.args["field"] ?? Self.defaultUnknownField)
            let read = try await sharing.labReadUnknownField(tripID: tripID, field: field)
            var result = status()
            result["field"] = .string(field)
            result["value"] = .optional(read.value)
            result["overrideName"] = .optional(read.overrideName)
            result["changeTag"] = .optional(read.changeTag)
            return result
        case "saveLog":
            let minutes = Int((try? command.argument("minutes")) ?? "") ?? 30
            return try saveLog(minutes: minutes)
        case "backup":
            // A backup like the daily one, of the library as it is now.
            let library = try requireLibrary()
            let folder = try LibraryBackup.makeBackup(.daily, location: library, defaults: .standard)
            var result = status()
            result["backup"] = .string(folder.lastPathComponent)
            return result
        case "restoreBackup":
            // As "Restore…" in Settings, short of the relaunch: the script
            // has the helper start the app again with the lab's arguments,
            // and the restore runs then, before the store opens.
            let library = try requireLibrary()
            let name = try command.argument("backup")
            guard LibraryBackup.list(location: library).contains(where: { $0.folderName == name }) else {
                throw SharingLabError.notFound("backup \(name)")
            }
            try LibraryBackup.scheduleRestore(from: library.backupsFolder.appending(path: name, directoryHint: .isDirectory), location: library)
            var result = status()
            result["restorePending"] = .bool(LibraryBackup.hasPendingRestore(location: library))
            return result
        default:
            throw SharingLabError.unknownOperation(command.op)
        }
    }

    /// Writes this app's log to `logs/app.log` in the mailbox: the
    /// diagnostics journal (the app's own record of its recent events,
    /// always there), then this process's lines in the system log of the
    /// last minutes. macOS may refuse a standard user even its own process's
    /// system log; the file then says so, and the journal still is there.
    private func saveLog(minutes: Int) throws -> [String: SharingLabValue] {
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var lines: [String] = ["# Diagnostics journal (the app's last \(MomentsLog.journal.capacity) events)"]
        for event in MomentsLog.journal.recent {
            let date: String = event.date.formatted(format)
            lines.append("\(date) \(event.line)")
        }
        var systemLog = "read"
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let since = Date().addingTimeInterval(-Double(min(max(minutes, 1), 24 * 60)) * 60)
            let entries = try store.getEntries(at: store.position(date: since))
            lines.append("# System log of this process, last \(minutes) minutes")
            for entry in entries {
                guard let log = entry as? OSLogEntryLog else { continue }
                let date: String = log.date.formatted(format)
                lines.append("\(date) [\(log.subsystem):\(log.category)] \(log.composedMessage)")
            }
        } catch {
            systemLog = "unavailable"
            let code = DiagnosticSanitizer.errorCode(of: error)
            lines.append("# The system log could not be read here (\(code.domain) \(code.code))")
        }
        let folder = mailbox.folder.appending(path: "logs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "app.log")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
        return ["lines": .int(lines.count), "systemLog": .string(systemLog)]
    }

    private func requireLibrary() throws -> LibraryLocation {
        guard let library else { throw SharingLabError.refused("this Mac has no library folder") }
        return library
    }

    private func requireDevelopment() throws {
        let current = self.environment()
        guard current == "development" else {
            throw SharingLabError.refused("the lab only uses CloudKit's development environment; this build uses \(current)")
        }
    }

    static let defaultUnknownField = "labUnknownField"

    /// Ensures a lab unknown-field name is a valid CloudKit field identifier
    /// and is not a system field or any field Moments already writes on Trip.
    static func validateUnknownField(_ name: String) throws -> String {
        guard !name.isEmpty,
              let first = name.first, first.isASCII && first.isLetter,
              name.allSatisfy({ (character: Character) -> Bool in character.isASCII && (character.isLetter || character.isNumber || character == "_") }) else {
            throw SharingLabError.refused("field name must be a CloudKit identifier, not \(name)")
        }
        let known: Set<String> = SyncRecordType.trip.spec.fieldNames
            .union([SyncSchema.idField, SyncSchema.formatField])
        guard !known.contains(name) else {
            throw SharingLabError.refused("field '\(name)' is already part of Trip's sync schema")
        }
        return name
    }

    // MARK: Reading

    func status() -> [String: SharingLabValue] {
        let sync = sharing.sync
        return [
            "phase": .string(Self.phaseName(sharing.phase)),
            "environment": .string(self.environment()),
            "bundle": .optional(Bundle.main.bundleIdentifier),
            "version": .optional(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String),
            "sharedTrips": .array(sharing.sharedTripIDs.sorted().map { .string($0) }),
            "joining": .optional(sharing.joining.map { (joining: SharingController.Joining) -> String in Self.joiningName(joining) }),
            "lastError": .optional(sharing.lastError),
            // The script reads this Mac's own lines from the system log by
            // it (one build in two test users shows under one path there).
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
            "exitProblem": .optional(sharing.exitProblem.map { (reason: ShareExit.Reason) -> String in Self.exitProblemName(reason) }),
            "offline": .bool(sharing.pretendsOffline),
            "sync": .object([
                "pending": .int(sync.pendingCount),
                "syncing": .bool(sync.isSyncing),
                "lastSync": .optional(sync.lastSync.map { ISO8601DateFormatter().string(from: $0) }),
                // What the page says went wrong (`SyncTrouble`), and its codes.
                "trouble": .optional(sync.trouble?.rawValue),
                "errorCode": .optional(sync.lastErrorCode),
                "storageFull": .bool(sync.storageFull),
                "catchingUp": .bool(sync.catchingUp),
                "needsUpdate": .bool(sync.needsUpdate),
            ]),
            "account": .object([
                "phase": .string(Self.phaseName(sharing.phase)),
                "accountProblem": .optional(sharing.accountProblem?.rawValue),
                "engineRunning": .bool(sharing.labEngineRunning),
            ]),
            "restore": Self.restoreValue(BackupRestoreNotice.read(.standard)),
        ]
    }

    /// The restore the last launch carried out, as the Settings page
    /// reports it: which backup's date, or why it failed.
    static func restoreValue(_ notice: BackupRestoreNotice?) -> SharingLabValue {
        guard let notice else { return .null }
        return .object([
            "backupDate": .optional(notice.restoredBackupDate.map { (date: Date) -> String in ISO8601DateFormatter().string(from: date) }),
            "failure": .optional(notice.failure),
        ])
    }

    /// What this Mac shows: trips with their photos (whose they are, which
    /// have a preview) and every photo memory with whose it is. The lab's
    /// texts are synthetic, so they are reported as they are.
    func snapshot() -> [String: SharingLabValue] {
        let context = ModelContext(container)
        let trips: [Trip] = (try? context.fetch(FetchDescriptor<Trip>())) ?? []
        let previews = self.previews
        let shared = SyncModelCoding.sharedSourceRaw
        let tripValues: [SharingLabValue] = trips.sorted { $0.id < $1.id }.map { (trip: Trip) -> SharingLabValue in
            let items = trip.items.filter { $0.deletedAt == nil }
            let fromPartner = items.filter { $0.sourceRaw == shared }
            let withPreview = fromPartner.filter { (item: MediaItem) -> Bool in
                guard let previews else { return false }
                return FileManager.default.fileExists(atPath: previews.url(mediaID: item.id).path)
            }
            return .object([
                "id": .string(trip.id),
                "name": .string(trip.effectiveName),
                "photos": .array(items.map(\.id).sorted().map { .string($0) }),
                "fromPartner": .int(fromPartner.count),
                "partnerPreviews": .int(withPreview.count),
                "shared": .bool(sharing.isShared(tripID: trip.id)),
            ])
        }
        let memories: [Memory] = (try? context.fetch(FetchDescriptor<Memory>())) ?? []
        let memoryValues: [SharingLabValue] = memories.sorted { $0.id < $1.id }.map { (memory: Memory) -> SharingLabValue in
            let author = memory.authorAccountID
            return .object([
                "id": .string(memory.id),
                "photo": .optional(memory.mediaItem?.id ?? memory.mediaID),
                "text": .string(memory.text),
                "mine": .bool(author == nil || author == MomentsAccount.localID),
            ])
        }
        var result = status()
        result["trips"] = .array(tripValues)
        result["memories"] = .array(memoryValues)
        return result
    }

    static func phaseName(_ phase: SharingController.Phase) -> String {
        switch phase {
        case .unavailable: "unavailable"
        case .checking: "checking"
        case .signedOut: "signedOut"
        case .notShared: "notShared"
        case .invited: "invited"
        case .shared(let isOwner): isOwner ? "sharedOwner" : "sharedPartner"
        }
    }

    /// Why leaving or ending the share left this Mac in it.
    static func exitProblemName(_ reason: ShareExit.Reason) -> String {
        switch reason {
        case .offline: "offline"
        case .refused: "refused"
        case .unsent(let count): "unsent:\(count)"
        }
    }

    static func joiningName(_ joining: SharingController.Joining) -> String {
        switch joining {
        case .inProgress: "inProgress"
        case .failed(let message): "failed: \(message ?? "")"
        }
    }

    // MARK: Writing

    struct SeedTrip: Decodable {
        var id: String
        var name: String
        var photos: Int
        /// Where the trip sits among all the lab's trips: its week, place
        /// and colours. Each Mac's trips take different places, so the
        /// partner's own photos never look like copies of the owner's.
        var index: Int?
    }

    /// Trips of synthetic photos (coloured gradients, coordinates near 0,0)
    /// with real JPEG files behind them, so sharing makes and uploads real
    /// previews. A trip that is already here is left as it is.
    private func seed(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let raw = try command.argument("trips")
        let trips = try JSONDecoder().decode([SeedTrip].self, from: Data(raw.utf8))
        let context = container.mainContext
        let existing = Set(((try? context.fetch(FetchDescriptor<Trip>())) ?? []).map(\.id))
        let folder = originals
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zone = TimeZone(identifier: "UTC") ?? .gmt
        let base = Date(timeIntervalSince1970: 1_714_550_400) // 2024-05-01 08:00 UTC
        for (position, spec) in trips.enumerated() where !existing.contains(spec.id) {
            let tripIndex = spec.index ?? position
            let start = base.addingTimeInterval(Double(tripIndex) * 7 * 86_400)
            let trip = Trip(
                id: spec.id,
                name: spec.name,
                startDate: start,
                endDate: start.addingTimeInterval(Double(max(spec.photos, 1)) * 3_600),
                updatedBy: MomentsAccount.localID,
                overrideName: spec.name,
                confirmedAt: .now
            )
            context.insert(trip)
            var items: [MediaItem] = []
            for index in 0..<spec.photos {
                let id = "\(spec.id)-p\(index)"
                let file = folder.appending(path: "\(id).jpg")
                try Self.writeImage(to: file, hue: Double((tripIndex * 5 + index) % 12) / 12)
                let date = start.addingTimeInterval(Double(index) * 3_600)
                let item = MediaItem(
                    id: id,
                    captureDate: date,
                    latitude: 0.01 * Double(tripIndex + 1),
                    longitude: 0.001 * Double(index + 1),
                    kind: .photo,
                    width: 1_200,
                    height: 800,
                    source: .file,
                    title: "Lab photo \(index + 1)",
                    tripID: spec.id,
                    updatedBy: MomentsAccount.localID,
                    originalBookmarkData: Data((OriginalMediaBookmark.pathFallbackPrefix + file.path).utf8),
                    originalFileName: file.lastPathComponent,
                    localDayKey: ImportOrganizer.localDayKey(for: date, in: zone),
                    importedAt: .now,
                    timeZoneIdentifier: zone.identifier
                )
                context.insert(item)
                items.append(item)
            }
            trip.items.append(contentsOf: items)
        }
        try context.save()
        return snapshot()
    }

    private func writeMemory(photoID: String, text: String) throws {
        let context = container.mainContext
        let id = photoID
        guard let item = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })).first else {
            throw SharingLabError.notFound("photo \(photoID)")
        }
        guard NoteApplier.writeOwnWords(text, on: item, context: context) != nil else {
            throw SharingLabError.refused("empty memory")
        }
        try context.save()
    }

    private func renameTrip(_ tripID: String, to name: String) throws {
        let context = container.mainContext
        let id = tripID
        guard let trip = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first else {
            throw SharingLabError.notFound("trip \(tripID)")
        }
        trip.overrideName = name
        trip.updatedAt = .now
        trip.updatedBy = MomentsAccount.localID
        try context.save()
    }

    /// A diagonal two-colour gradient: different for every photo, so each
    /// preview is a real image of its own.
    static func writeImage(to url: URL, hue: Double) throws {
        let width = 1_200
        let height = 800
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { throw SharingLabError.refused("no drawing context") }
        let colors = [Self.color(hue: hue, brightness: 0.95), Self.color(hue: hue + 0.15, brightness: 0.55)] as CFArray
        guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) else {
            throw SharingLabError.refused("no gradient")
        }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw SharingLabError.refused("no image")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw SharingLabError.refused("image not written") }
    }

    private static func color(hue: Double, brightness: Double) -> CGColor {
        let h = (hue.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * 6
        let sector = Int(h)
        let f = h - Double(sector)
        let s = 0.6
        let p = brightness * (1 - s)
        let q = brightness * (1 - s * f)
        let t = brightness * (1 - s * (1 - f))
        let (r, g, b): (Double, Double, Double)
        switch sector {
        case 0: (r, g, b) = (brightness, t, p)
        case 1: (r, g, b) = (q, brightness, p)
        case 2: (r, g, b) = (p, brightness, t)
        case 3: (r, g, b) = (p, q, brightness)
        case 4: (r, g, b) = (t, p, brightness)
        default: (r, g, b) = (brightness, p, q)
        }
        return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}
#endif
