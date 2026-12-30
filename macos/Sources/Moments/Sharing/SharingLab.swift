// high-risk: sharing: the sharing lab's hooks, which drive the whole sharing flow in a debug build
#if DEBUG
import AVFoundation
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
    static let phonePushOnlyArgument = "-MomentsPhonePushOnly"

    /// The mailbox folder from the launch arguments, if this is a lab run.
    static var folder: URL? { folder(arguments: ProcessInfo.processInfo.arguments) }

    static func folder(arguments: [String]) -> URL? {
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count else { return nil }
        let path = arguments[index + 1]
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static var isEnabled: Bool { folder != nil }
    /// Debug lab iPhone push-only sync mode; honored only alongside `-MomentsSharingLab`.
    static var isPhonePushOnly: Bool { isPhonePushOnly(arguments: ProcessInfo.processInfo.arguments) }
    static func isPhonePushOnly(arguments: [String]) -> Bool {
        folder(arguments: arguments) != nil && arguments.contains(phonePushOnlyArgument)
    }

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
    /// Where own-zone person avatars live; a temporary folder in tests.
    private let avatars: PersonAvatarFiles?
    /// Where voice memory audio files (`Own/` and `Cache/`) live.
    private let voiceAudioRoot: URL
    /// The CloudKit environment of this build; tests set it.
    private let environment: () -> String
    /// The library the `backup` and `restoreBackup` steps work on: the
    /// app's own on the lab Mac, a temporary folder in tests.
    private let library: LibraryLocation?
    private var loop: Task<Void, Never>?
    /// Keeps the Mac awake and the app out of App Nap while the lab runs:
    /// its user is in the background, where macOS would otherwise slow it.
    private var activity: NSObjectProtocol?
    private lazy var dailySendQueue: DailySendQueue = {
        let previewFiles = self.previews ?? SharedPreviewFiles(folder: originals.appending(path: "daily-previews", directoryHint: .isDirectory))
        let dispatcher = LiveDailySendDispatcher(
            modelContainer: container, previews: previewFiles,
            hasSlot: { [weak sharing] target in await sharing?.hasDailySyncSlot(for: target) ?? false },
            enqueueInSlot: { [weak sharing] id, target in try await sharing?.enqueueDailyMoment(id: id, target: target, scheduleSync: false) ?? false },
            discardInSlot: { [weak sharing] id, target in _ = await sharing?.discardPendingDailyMoment(id: id, target: target) },
            scheduleSync: { [weak sharing] in await MainActor.run { _ = sharing?.scheduleSync(after: 0, readZone: false) } }
        )
        return DailySendQueue(dispatcher: dispatcher, isDailyCirclesEnabled: { [weak sharing] in sharing?.labDailyCirclesEnabled ?? DailyCirclesFlag.isEnabled })
    }()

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
            previews: SharedPreviewFiles.standard, avatars: PersonAvatarFiles.standard,
            voiceAudioRoot: VoiceAudioStore.shared.rootFolder,
            environment: { SharingLab.cloudEnvironment },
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
        avatars: PersonAvatarFiles? = nil,
        voiceAudioRoot: URL? = nil,
        environment: @escaping () -> String,
        library: LibraryLocation? = nil
    ) {
        self.mailbox = mailbox
        self.sharing = sharing
        self.container = container
        self.originals = originals
        self.previews = previews
        self.avatars = avatars
        self.voiceAudioRoot = voiceAudioRoot ?? VoiceAudioStore.shared.rootFolder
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
        if SharingLabChapterProbe.operations.contains(command.op) {
            try requireDevelopment()
            let sharing = self.sharing
            return try await SharingLabChapterProbe.live(library: requireLibrary(), cloud: { sharing.labCloud }).perform(command)
        }
        if SharingLabGateProbe.operations.contains(command.op) {
            try requireDevelopment()
            let sharing = self.sharing
            return try await SharingLabGateProbe(cloud: { sharing.labCloud }).perform(command)
        }
        if SharingLabStopProbe.operations.contains(command.op) {
            try requireDevelopment()
            let sharing = self.sharing
            return try await SharingLabStopProbe(cloud: { sharing.labCloud }).perform(command)
        }
        if SharingLabSpellingProbe.operations.contains(command.op) {
            try requireDevelopment()
            let sharing = self.sharing
            return try await SharingLabSpellingProbe(cloud: { sharing.labCloud }).perform(command)
        }
        if SharingLabEngineProbe.operations.contains(command.op) {
            try requireDevelopment()
            let sharing = self.sharing
            return try await SharingLabEngineProbe(cloud: { sharing.labCloud }).perform(command)
        }
        if SharingLabRequestProbe.operations.contains(command.op) {
            try requireDevelopment()
            let sharing = self.sharing
            return try await SharingLabRequestProbe(cloud: { sharing.labCloud }).perform(command)
        }
        switch command.op {
        case "ping":
            return status()
        case "seed":
            return try seed(command)
        case "seedOwnZone":
            return try seedOwnZone(command)
        case "snapshot":
            return snapshot()
        case "writeMemory":
            try writeMemory(photoID: command.argument("photo"), text: command.argument("text"))
            return snapshot()
        case "setFavorite":
            let value = try command.argument("favorite")
            guard value == "true" || value == "false" else {
                throw SharingLabError.refused("favorite is true or false, not \(value)")
            }
            try setFavorite(photoID: command.argument("photo"), isFavorite: value == "true")
            return snapshot()
        case "deletePhoto":
            try deletePhoto(photoID: command.argument("photo"))
            return snapshot()
        case "phoneCreatePrivateChapter": try requirePhonePushOnly(); return try phoneCreatePrivateChapter(command)
        case "phoneAddMediaToTrip": try requirePhonePushOnly(); return try phoneAddMediaToTrip(command)
        case "phoneRenameTrip": try requirePhonePushOnly(); return try phoneRenameTrip(command)
        case "phoneLocalDeleteMedia": try requirePhonePushOnly(); return try phoneLocalDeleteMedia(command)
        case "fetchOwnPreview":
            try requireDevelopment()
            let photoID = try command.argument("photo")
            let fetched = await sharing.ownPreviewTransport?.fetchPreview(mediaID: photoID)
            var result = snapshot()
            result["fetched"] = .bool(fetched != nil)
            result["photo"] = .string(photoID)
            return result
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
        case "inviteByLink", "plainLink":
            // The link the Invite button hands to any app, and the one that
            // 1.2.0 handed out, which nobody was added for.
            try requireDevelopment()
            let list = try command.argument("trips")
            let trips = Set(list.split(separator: ",").map { (part: Substring) -> String in String(part) })
            let link: URL = command.op == "plainLink"
                ? try await sharing.labPlainLink(tripIDs: trips)
                : try await sharing.labInviteByLink(tripIDs: trips)
            var result = status()
            result["url"] = .string(link.absoluteString)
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
        case "unsent":
            // What still waits in every zone, own ones included, share or not.
            try requireDevelopment()
            var result = status()
            result["engines"] = .array(await sharing.labUnsent().map { (engine: (zones: [LabUnsent], lastFailure: String?)) -> SharingLabValue in
                .object([
                    "lastFailure": .optional(engine.lastFailure),
                    "zones": .array(engine.zones.map { (zone: LabUnsent) -> SharingLabValue in
                        .object(["zone": .string(zone.zone), "kinds": .object(zone.kinds.mapValues { .int($0) })])
                    }),
                ])
            })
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
            dailySendQueue.clearForAccountSwitch()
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
            let formatText = (try? command.argument("format")) ?? "\(SyncFormat.current + 1)"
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
        case "setCoupleRituals":
            let value = try command.argument("enabled")
            guard value == "true" || value == "false" else {
                throw SharingLabError.refused("enabled is true or false, not \(value)")
            }
            sharing.testCoupleRitualsEnabled = (value == "true")
            var result = status()
            result["coupleRitualsEnabled"] = .bool(value == "true")
            return result
        case "seedCoupleRituals":
            try seedCoupleRituals(command)
            return snapshot()
        case "setDailyCircles":
            let enabled = try Self.parseBool(command.argument("enabled"), name: "enabled")
            sharing.testDailyCirclesEnabled = enabled
            var result = status(); result["dailyCirclesEnabled"] = .bool(enabled); return result
        case "setVoiceMemories":
            let enabled = try Self.parseBool(command.argument("enabled"), name: "enabled")
            sharing.testVoiceMemoriesEnabled = enabled
            var result = status(); result["voiceMemoriesEnabled"] = .bool(enabled); return result
        case "seedVoiceMemory":
            try seedVoiceMemory(command); return snapshot()
        case "editVoiceTranscript":
            try editVoiceTranscript(command); return snapshot()
        case "evictVoiceCache":
            VoiceAudioStore.removeAudioFiles(voiceIDs: [try command.argument("id")], bucket: .cache, in: voiceAudioRoot)
            return snapshot()
        case "fetchVoiceAudio":
            try requireDevelopment()
            return try await fetchVoiceAudio(command)
        case "writeComment":
            try writeComment(memoryID: command.argument("memory"), text: command.argument("text"), id: command.args["id"])
            return snapshot()
        case "createCircle":
            try requireDevelopment(); try requireDailyCircles()
            let kindRaw = command.args["kind"] ?? DailyCircle.Kind.group.rawValue
            guard let kind = DailyCircle.Kind(rawValue: kindRaw) else { throw SharingLabError.refused("kind is group or direct, not \(kindRaw)") }
            let created = try await sharing.createCircle(id: command.argument("id"), name: command.argument("name"), kind: kind, ownerDisplayName: command.args["ownerDisplayName"] ?? "")
            var result = snapshot(); result["circleID"] = .string(created.circleID); return result
        case "inviteCircle":
            try requireDevelopment(); try requireDailyCircles()
            let circleID = try command.argument("circle")
            let url = try await sharing.labInviteCircle(circleID: circleID, account: command.argument("account"))
            var result = status(); result["url"] = .string(url.absoluteString); result["circleID"] = .string(circleID); return result
        case "leaveCircle":
            try requireDevelopment(); try requireDailyCircles()
            try await sharing.leaveCircle(circleID: command.argument("circle")); return snapshot()
        case "dissolveCircle":
            try requireDevelopment(); try requireDailyCircles()
            try await sharing.dissolveCircle(circleID: command.argument("circle")); return snapshot()
        case "sendDailyMoment":
            try requireDevelopment(); try requireDailyCircles(); return try await sendDailyMoment(command)
        case "seedDailyReply":
            try requireDailyCircles(); try seedDailyReply(command); return snapshot()
        case "seedDailyReaction":
            try requireDailyCircles(); try seedDailyReaction(command); return snapshot()
        case "promoteDailyMoment":
            try requireDailyCircles(); return try promoteDailyMoment(command)
        case "setPersonBinding":
            try requireDailyCircles(); try setPersonBinding(command); return snapshot()
        case "inspectOwnZoneBinding":
            try requireDevelopment()
            let info = try await sharing.labInspectOwnZoneBinding()
            var result = status()
            result["ownZoneBinding"] = .object([
                "presentInOwnZone": .bool(info.presentInOwnZone), "isKeyedRecordName": .bool(info.isKeyedRecordName),
                "recordType": .optional(info.recordType), "plaintextFields": .array(info.plaintextFields.map { .string($0) }),
                "encryptedFieldCount": .int(info.encryptedFieldCount), "presentInSharedOrCircle": .bool(info.presentInSharedOrCircle),
            ])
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

    private func requireDailyCircles() throws {
        guard sharing.labDailyCirclesEnabled else {
            throw SharingLabError.refused("DailyCirclesFlag is off")
        }
    }

    private func requirePhonePushOnly() throws {
        guard sharing.phonePushOnly else {
            throw SharingLabError.refused("phone lab command requires \(SharingLab.phonePushOnlyArgument)")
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
        let ownSync = sharing.ownSync
        return [
            "phase": .string(Self.phaseName(sharing.phase)),
            "environment": .string(self.environment()),
            "bundle": .optional(Bundle.main.bundleIdentifier),
            "version": .optional(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String),
            "sharedTrips": .array(sharing.sharedTripIDs.sorted().map { .string($0) }),
            "ownZoneActive": .bool(sharing.isOwnZoneActive),
            "phonePushOnly": .bool(sharing.phonePushOnly),
            "dailyCirclesEnabled": .bool(sharing.labDailyCirclesEnabled),
            "voiceMemoriesEnabled": .bool(sharing.labVoiceMemoriesEnabled),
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
            "ownSync": .object([
                "pending": .int(ownSync.pendingCount),
                "syncing": .bool(ownSync.isSyncing),
                "lastSync": .optional(ownSync.lastSync.map { ISO8601DateFormatter().string(from: $0) }),
                "trouble": .optional(ownSync.trouble?.rawValue),
                "errorCode": .optional(ownSync.lastErrorCode),
                "storageFull": .bool(ownSync.storageFull),
                "catchingUp": .bool(ownSync.catchingUp),
                "needsUpdate": .bool(ownSync.needsUpdate),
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
        let tripValues: [SharingLabValue] = trips.sorted { $0.id < $1.id }.map { (trip: Trip) -> SharingLabValue in
            let items = trip.items.filter { $0.deletedAt == nil }
            let fromPartner = items.filter { !SyncModelCoding.isOwnPhoto($0) }
            let withPreview = fromPartner.filter { (item: MediaItem) -> Bool in
                guard let previews else { return false }
                return FileManager.default.fileExists(atPath: previews.url(mediaID: item.id).path)
            }
            return .object([
                "id": .string(trip.id),
                "name": .string(ChapterDisplayTitleResolver.realTitleForSharing(trip)),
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
        let people: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        let faces: [FaceObservation] = (try? context.fetch(FetchDescriptor<FaceObservation>())) ?? []
        let faceCountByPerson = Dictionary(grouping: faces.compactMap(\.personID), by: { $0 }).mapValues(\.count)
        let decisions = (try? SyncModelCoding.decisionSnapshot(in: context)) ?? SyncModelCoding.DecisionSnapshot()
        let avatarFiles = self.avatars
        let peopleValues: [SharingLabValue] = people.sorted { $0.id < $1.id }.map { (person: Person) -> SharingLabValue in
            let hasAvatar: Bool = avatarFiles.map { FileManager.default.fileExists(atPath: $0.url(personID: person.id).path) } ?? false
            return .object([
                "id": .string(person.id),
                "name": .optional(person.name),
                "relation": .optional(decisions.relations[person.id]),
                "hasAvatar": .bool(hasAvatar),
                "faceCount": .int(faceCountByPerson[person.id] ?? 0),
            ])
        }
        let groupValues: [SharingLabValue] = decisions.peopleGroups
            .filter { CrossDeviceSyncKeys.decisionKey(fromSyncedRecordID: $0.id) == nil }
            .sorted { $0.id < $1.id }
            .map { (record: SyncRecord) -> SharingLabValue in
                let members = OwnZonePeopleCodec.decodeMemberIDs(record.string("memberPersonIDs")).sorted()
                return .object([
                    "id": .string(record.id),
                    "name": .optional(record.string("name")),
                    "members": .array(members.map { .string($0) }),
                ])
            }
        let knownPlacesValues: [SharingLabValue] = {
            guard let bookRecord = decisions.knownPlaceBook,
                  let data = bookRecord.data("payloadData"),
                  let text = String(data: data, encoding: .utf8) else { return [] }
            let book = KnownPlaceBook.decode(text)
            return book.places.sorted { $0.id < $1.id }.map { (place: KnownPlace) -> SharingLabValue in
                .object([
                    "id": .string(place.id),
                    "name": .string(place.name),
                    "role": .string(place.role.rawValue),
                ])
            }
        }()
        let favorites: [Favorite] = (try? context.fetch(FetchDescriptor<Favorite>())) ?? []
        let favoritePhotoIDs: [String] = favorites
            .filter { $0.isFavorite }
            .compactMap(\.mediaID)
            .sorted()
        let allItems: [MediaItem] = (try? context.fetch(FetchDescriptor<MediaItem>())) ?? []
        let cachedPreviews: [String] = allItems
            .filter { item in
                guard item.deletedAt == nil, let previews else { return false }
                return FileManager.default.fileExists(atPath: previews.url(mediaID: item.id).path)
            }
            .map(\.id)
            .sorted()
        let stamps: [MemoryStamp] = (try? context.fetch(FetchDescriptor<MemoryStamp>())) ?? []
        let stampValues: [SharingLabValue] = stamps.sorted { $0.id < $1.id }.map { s in
            .object([
                "id": .string(s.id),
                "memoryID": .string(s.memoryID),
                "stampKindRaw": .optional(s.stampKindRaw),
                "mine": .bool(AuthorNames.isLocal(s.accountID)),
            ])
        }
        let capsules: [TimeCapsule] = (try? context.fetch(FetchDescriptor<TimeCapsule>())) ?? []
        let capsuleValues: [SharingLabValue] = capsules.sorted { $0.id < $1.id }.map { c in
            .object([
                "id": .string(c.id),
                "mediaID": .optional(c.mediaID),
                "tripID": .optional(c.tripID),
                "unlockDayKey": .string(c.unlockDayKey),
                "mine": .bool(AuthorNames.isLocal(c.authorAccountID)),
            ])
        }
        let milestones: [MilestoneDate] = (try? context.fetch(FetchDescriptor<MilestoneDate>())) ?? []
        let milestoneValues: [SharingLabValue] = milestones.sorted { $0.id < $1.id }.map { m in
            .object([
                "id": .string(m.id),
                "dayKey": .string(m.dayKey),
                "linkedTripID": .optional(m.linkedTripID),
                "mine": .bool(AuthorNames.isLocal(m.createdByAccountID)),
            ])
        }
        let wishes: [WishlistPlace] = (try? context.fetch(FetchDescriptor<WishlistPlace>())) ?? []
        let wishValues: [SharingLabValue] = wishes.sorted { $0.id < $1.id }.map { w in
            .object([
                "id": .string(w.id),
                "displayName": .string(w.displayName),
                "visitedTripID": .optional(w.visitedTripID),
                "mine": .bool(AuthorNames.isLocal(w.proposedByAccountID)),
            ])
        }
        let comments: [Comment] = (try? context.fetch(FetchDescriptor<Comment>())) ?? []
        let activeMediaCount = allItems.filter { $0.deletedAt == nil }.count
        // Daily-circle snapshots never expose remark/reply text, member names, or sealed content.
        let dailyCircleValues: [SharingLabValue] = ((try? context.fetch(FetchDescriptor<DailyCircle>())) ?? []).sorted { $0.id < $1.id }.map { c in
            .object(["id": .string(c.id), "zoneName": .string(c.zoneName), "isSharedDatabase": .bool(c.isSharedDatabase),
                     "kind": .string(c.kindRaw), "mine": .bool(!c.isSharedDatabase)])
        }
        let dailyMomentValues: [SharingLabValue] = ((try? context.fetch(FetchDescriptor<DailyMoment>())) ?? [])
            .filter { $0.deletedAt == nil }.sorted { $0.id < $1.id }.map { m in
                let key = SharedPreview.dailyMomentPreviewKey(momentID: m.id)
                let hasPreview = previews.map { FileManager.default.fileExists(atPath: $0.url(mediaID: key).path) } ?? false
                return .object(["id": .string(m.id), "circleID": .string(m.circleID), "mediaKind": .string(m.mediaKindRaw),
                                "hasRemark": .bool(!m.remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                                "hasPreview": .bool(hasPreview), "promotedMediaID": .optional(m.promotedMediaID),
                                "promotedTripID": .optional(m.promotedTripID), "mine": .bool(AuthorNames.isLocal(m.authorAccountID))])
            }
        let dailyReplyValues: [SharingLabValue] = ((try? context.fetch(FetchDescriptor<DailyReply>())) ?? []).sorted { $0.id < $1.id }.map { r in
            .object(["id": .string(r.id), "dailyMomentID": .string(r.dailyMomentID),
                     "hasText": .bool(!r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                     "mine": .bool(AuthorNames.isLocal(r.authorAccountID))])
        }
        let dailyReactionValues: [SharingLabValue] = ((try? context.fetch(FetchDescriptor<DailyReaction>())) ?? []).sorted { $0.id < $1.id }.map { r in
            .object(["id": .string(r.id), "dailyMomentID": .string(r.dailyMomentID), "isLiked": .bool(r.isLiked),
                     "mine": .bool(AuthorNames.isLocal(r.accountID))])
        }
        let bindingValues: [SharingLabValue] = readPersonBindings(in: context).values.values.sorted { $0.personID < $1.personID }.map { b in
            let targetLabel: String = { switch b.target { case .partner: return "partner"; case .circle(let id): return "circle:\(id)" } }()
            return .object(["personID": .string(b.personID), "target": .string(targetLabel), "autoSend": .bool(b.autoSend)])
        }
        let voiceRoot = self.voiceAudioRoot
        let voiceValues: [SharingLabValue] = ((try? context.fetch(FetchDescriptor<VoiceMemory>())) ?? [])
            .sorted { $0.id < $1.id }
            .map { v in
                let found = VoiceAudioStore.existingAudioFileURL(for: v.id, in: voiceRoot)
                return .object([
                    "id": .string(v.id),
                    "mediaID": .string(v.mediaID),
                    "durationSeconds": .number(v.durationSeconds),
                    "byteCount": .int(v.byteCount),
                    "audioSHA256": .string(v.audioSHA256),
                    "transcript": .optional(v.transcript),
                    "hasAudio": .bool(found != nil),
                    "hasCachedAudio": .bool(found?.bucket == .cache),
                    "mine": .bool(AuthorNames.isLocal(v.authorAccountID)),
                ])
            }
        var result = status()
        result["trips"] = .array(tripValues)
        result["memories"] = .array(memoryValues)
        result["people"] = .array(peopleValues)
        result["peopleGroups"] = .array(groupValues)
        result["knownPlaces"] = .array(knownPlacesValues)
        result["favorites"] = .array(favoritePhotoIDs.map { .string($0) })
        result["ownPreviewsCached"] = .array(cachedPreviews.map { .string($0) })
        result["memoryStamps"] = .array(stampValues)
        result["timeCapsules"] = .array(capsuleValues)
        result["milestoneDates"] = .array(milestoneValues)
        result["wishlistPlaces"] = .array(wishValues)
        result["mediaItemCount"] = .int(activeMediaCount)
        result["commentCount"] = .int(comments.count)
        result["faceObservationCount"] = .int(faces.count)
        result["dailyCircles"] = .array(dailyCircleValues)
        result["dailyMoments"] = .array(dailyMomentValues)
        result["dailyReplies"] = .array(dailyReplyValues)
        result["dailyReactions"] = .array(dailyReactionValues)
        result["personBindings"] = .array(bindingValues)
        result["voiceMemories"] = .array(voiceValues)
        return result
    }

    private func seedCoupleRituals(_ command: SharingLabCommand) throws {
        let context = ModelContext(container)
        let prefix = command.args["prefix"] ?? "lab-ritual"
        let now = Date()
        if let memoryID = command.args["memory"], !memoryID.isEmpty {
            context.insert(MemoryStamp(
                memoryID: memoryID,
                accountID: MomentsAccount.localID,
                stampKindRaw: MemoryStampKind.love.rawValue,
                changedAt: now
            ))
        }
        context.insert(TimeCapsule(
            id: "\(prefix)-cap-standalone",
            authorAccountID: MomentsAccount.localID,
            title: "Synthetic letter",
            text: "Synthetic sealed lab letter",
            unlockDayKey: "2028-06-15",
            sealedAt: now,
            createdAt: now,
            updatedAt: now
        ))
        if let sharedPhoto = command.args["sharedPhoto"], !sharedPhoto.isEmpty {
            context.insert(TimeCapsule(
                id: "\(prefix)-cap-shared",
                mediaID: sharedPhoto,
                tripID: command.args["sharedTrip"],
                authorAccountID: MomentsAccount.localID,
                title: "Shared photo capsule",
                text: "Synthetic sealed shared photo letter",
                unlockDayKey: "2028-06-15",
                sealedAt: now,
                createdAt: now,
                updatedAt: now
            ))
        }
        if let privatePhoto = command.args["privatePhoto"], !privatePhoto.isEmpty {
            context.insert(TimeCapsule(
                id: "\(prefix)-cap-private",
                mediaID: privatePhoto,
                authorAccountID: MomentsAccount.localID,
                title: "Private photo capsule",
                text: "Synthetic sealed private photo letter",
                unlockDayKey: "2028-06-15",
                sealedAt: now,
                createdAt: now,
                updatedAt: now
            ))
        }
        context.insert(MilestoneDate(
            id: command.args["milestoneID"] ?? MilestoneDate.togetherStartID,
            title: "Lab Milestone",
            kind: command.args["milestoneID"] == nil ? .togetherStart : .custom,
            dayKey: "2022-06-15",
            repeatsYearly: true,
            linkedTripID: command.args["sharedTrip"],
            createdByAccountID: MomentsAccount.localID,
            createdAt: now,
            updatedAt: now,
            updatedBy: MomentsAccount.localID
        ))
        context.insert(WishlistPlace(
            id: "\(prefix)-wish",
            displayName: "Synthetic Harbor",
            cityName: "Synthetic Harbor",
            countryCode: "JP",
            proposedByAccountID: MomentsAccount.localID,
            reason: "Autumn light",
            visitedTripID: command.args["sharedTrip"],
            createdAt: now,
            updatedAt: now,
            updatedBy: MomentsAccount.localID
        ))
        try context.save()
    }

    private func seedVoiceMemory(_ command: SharingLabCommand) throws {
        let id = try command.argument("id")
        let photoID = try command.argument("photo")
        let transcript = command.args["transcript"].flatMap { $0.isEmpty ? nil : $0 }
        let duration = command.args["duration"].flatMap(Double.init) ?? 1.2
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        let tempM4A = originals.appending(path: "voice-\(id).m4a")
        try Self.writeSyntheticM4A(to: tempM4A, durationSeconds: duration)
        defer { try? FileManager.default.removeItem(at: tempM4A) }
        let stored = try VoiceAudioStore.storeSyncedAudio(
            from: tempM4A, voiceID: id, bucket: .own, in: voiceAudioRoot
        )
        let now = Date()
        let context = container.mainContext
        let targetID = id
        if let existing = try context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { $0.id == targetID })).first {
            existing.mediaID = photoID
            existing.durationSeconds = duration
            existing.codecRaw = VoiceMemoryRules.defaultCodecRaw
            existing.byteCount = stored.byteCount
            existing.audioSHA256 = stored.sha256
            existing.transcript = transcript
            existing.transcriptLocale = transcript == nil ? nil : "en-US"
            existing.transcriptStatusRaw = transcript == nil ? VoiceTranscriptState.ambient.rawValue : VoiceTranscriptState.ready.rawValue
            existing.updatedAt = now
        } else {
            context.insert(VoiceMemory(
                id: id,
                mediaID: photoID,
                authorAccountID: MomentsAccount.localID,
                durationSeconds: duration,
                codecRaw: VoiceMemoryRules.defaultCodecRaw,
                byteCount: stored.byteCount,
                audioSHA256: stored.sha256,
                waveformBins: WaveformBins.silent,
                transcript: transcript,
                transcriptLocale: transcript == nil ? nil : "en-US",
                transcriptStatusRaw: transcript == nil ? VoiceTranscriptState.ambient.rawValue : VoiceTranscriptState.ready.rawValue,
                createdAt: now,
                updatedAt: now
            ))
        }
        try context.save()
    }

    private func editVoiceTranscript(_ command: SharingLabCommand) throws {
        let id = try command.argument("id")
        let transcript = try command.argument("transcript")
        let context = container.mainContext
        guard let voice = try context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { $0.id == id })).first else {
            throw SharingLabError.notFound("voice memory \(id)")
        }
        voice.transcript = transcript
        voice.transcriptStatus = .edited
        voice.updatedAt = Date()
        try context.save()
    }

    private func fetchVoiceAudio(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        let id = try command.argument("id")
        let context = ModelContext(container)
        guard let voice = try context.fetch(FetchDescriptor<VoiceMemory>(predicate: #Predicate { $0.id == id })).first else {
            throw SharingLabError.notFound("voice memory \(id)")
        }
        let fetched = await VoiceAudioStore.shared.fetchAudioOnDemand(
            voiceID: voice.id,
            expectedSHA256: voice.audioSHA256,
            isOwn: AuthorNames.isLocal(voice.authorAccountID)
        )
        var result = snapshot()
        result["fetched"] = .bool(fetched != nil)
        return result
    }

    private static func writeSyntheticM4A(to url: URL, durationSeconds: Double) throws {
        let sampleRate = VoiceMemoryRules.sampleRateHz
        let frames = AVAudioFrameCount(max(1, Int((sampleRate * max(0.5, durationSeconds)).rounded())))
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw SharingLabError.refused("could not allocate synthetic audio buffer")
        }
        buffer.frameLength = frames
        if let channel = buffer.floatChannelData?[0] {
            let omega = 2.0 * Double.pi * 440.0 / sampleRate
            for idx in 0..<Int(frames) { channel[idx] = Float(sin(omega * Double(idx)) * 0.25) }
        }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: VoiceMemoryRules.targetBitRateBps,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private func writeComment(memoryID: String, text: String, id: String?) throws {
        let context = container.mainContext, targetID = memoryID
        guard try context.fetch(FetchDescriptor<Memory>(predicate: #Predicate { $0.id == targetID })).first != nil else {
            throw SharingLabError.notFound("memory \(memoryID)")
        }
        context.insert(Comment(id: (id?.isEmpty == false ? id! : UUID().uuidString), memoryID: memoryID, text: text, authorAccountID: MomentsAccount.localID))
        try context.save()
    }

    private func sendDailyMoment(_ command: SharingLabCommand) async throws -> [String: SharingLabValue] {
        let draftID = try command.argument("id")
        let targets = try Self.parseDailyRecipients(command.argument("target"))
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        let imageURL = originals.appending(path: "daily-\(draftID).jpg")
        try Self.writeImage(to: imageURL, hue: 0.12)
        let draft = DailySendDraft(id: draftID, recipients: targets, remarkText: command.args["remark"] ?? "",
                                   placeName: command.args["place"], captureDate: .now, authorAccountID: MomentsAccount.localID)
        if case .failure(let error) = dailySendQueue.enqueue(draft, imageSource: .encodedData(try Data(contentsOf: imageURL))) {
            throw SharingLabError.refused("daily send enqueue failed: \(error.reasonCode)")
        }
        if let undoMsRaw = command.args["undoAfterMs"], !undoMsRaw.isEmpty {
            guard let ms = Int(undoMsRaw), ms >= 0, ms <= 4_000 else { throw SharingLabError.refused("undoAfterMs must be 0...4000, not \(undoMsRaw)") }
            if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
            let restored = dailySendQueue.undo(draftID: draftID)
            await dailySendQueue.waitForInFlightCommits()
            let didSend: Bool = {
                guard let status = dailySendQueue.items.first(where: { $0.id == draftID })?.status, case .sent = status else { return false }
                return true
            }()
            var result = snapshot(); result["undone"] = .bool(restored != nil); result["sent"] = .bool(didSend); return result
        }
        if try Self.parseBool(command.args["commitNow"] ?? "true", name: "commitNow") {
            dailySendQueue.commitImmediately(draftID: draftID)
        } else {
            try? await Task.sleep(for: .seconds(DailyUndoSendStateMachine.undoWindowSeconds + 0.3)); dailySendQueue.tick()
        }
        await dailySendQueue.waitForInFlightCommits()
        guard let item = dailySendQueue.items.first(where: { $0.id == draftID }) else { throw SharingLabError.refused("daily send item missing after commit") }
        switch item.status {
        case .sent(let momentIDs):
            var result = snapshot()
            result["undone"] = .bool(false); result["sent"] = .bool(true)
            result["momentIDs"] = .array(momentIDs.values.sorted().map { .string($0) })
            return result
        case .failed(let reason): throw SharingLabError.refused("daily send failed: \(reason)")
        default: throw SharingLabError.refused("daily send did not settle")
        }
    }

    private func seedDailyReply(_ command: SharingLabCommand) throws {
        let momentID = try command.argument("moment"), text = try command.argument("text"), context = container.mainContext
        guard try context.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.id == momentID })).first != nil else {
            throw SharingLabError.notFound("daily moment \(momentID)")
        }
        let replyID = command.args["id"].flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        context.insert(DailyReply(id: replyID, dailyMomentID: momentID, authorAccountID: MomentsAccount.localID,
                                  authorDisplayName: command.args["authorDisplayName"] ?? "", text: text))
        try context.save()
    }

    private func seedDailyReaction(_ command: SharingLabCommand) throws {
        let momentID = try command.argument("moment"), liked = try Self.parseBool(command.args["liked"] ?? "true", name: "liked"), context = container.mainContext
        guard try context.fetch(FetchDescriptor<DailyMoment>(predicate: #Predicate { $0.id == momentID })).first != nil else {
            throw SharingLabError.notFound("daily moment \(momentID)")
        }
        if let existing = try DailyReaction.lookup(dailyMomentID: momentID, accountID: MomentsAccount.localID, in: context) {
            existing.isLiked = liked; existing.changedAt = .now
        } else {
            context.insert(DailyReaction(dailyMomentID: momentID, accountID: MomentsAccount.localID, isLiked: liked))
        }
        try context.save()
    }

    private func promoteDailyMoment(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let momentID = try command.argument("moment"), allowOthers = try Self.parseBool(command.args["allowOthers"] ?? "true", name: "allowOthers")
        let target: DailyPromotionTarget = try (command.args["trip"].flatMap { $0.isEmpty ? nil : $0 }).map { .existingChapter(tripID: $0) }
            ?? .newChapter(name: command.argument("chapterName"))
        let promoted = try DailyPromotionService.promote(momentID: momentID, to: target, in: container.mainContext, previews: previews,
                                                         dailyCirclesEnabled: sharing.labDailyCirclesEnabled, allowOthers: allowOthers)
        var result = snapshot()
        result["promotedTripID"] = .string(promoted.tripID); result["promotedMediaID"] = .string(promoted.mediaItemID)
        result["createdNewChapter"] = .bool(promoted.createdNewChapter); result["alreadyPromoted"] = .bool(promoted.alreadyPromoted)
        return result
    }

    private func setPersonBinding(_ command: SharingLabCommand) throws {
        let personID = try command.argument("person"), targetRaw = try command.argument("target")
        let autoSend = try Self.parseBool(command.args["autoSend"] ?? "false", name: "autoSend")
        let target: PersonRecipientTarget
        if targetRaw == "partner" || targetRaw == "couple" {
            target = .partner
        } else if targetRaw.hasPrefix("circle:"), !targetRaw.dropFirst("circle:".count).isEmpty {
            target = .circle(String(targetRaw.dropFirst("circle:".count)))
        } else {
            throw SharingLabError.refused("target is partner or circle:<id>, not \(targetRaw)")
        }
        let context = container.mainContext, relationsKey = PeopleDecisionKeys.relations
        let stored = (try? context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == relationsKey })).first)
            .flatMap { LibraryDecisions.decode($0.value) as? [String: String] } ?? [:]
        let relations = PersonRelations(stored: stored)
        let updated = try readPersonBindings(in: context).setting(target, autoSend: autoSend, for: personID, relation: relations.relation(of: personID), updatedAt: .now)
        guard let encoded = PersonBindingStore.encodePayload(updated) else { throw SharingLabError.refused("could not encode person bindings") }
        try upsertDecision(key: PeopleDecisionKeys.recipientBindings, value: encoded, now: .now, in: context)
        try context.save()
    }

    private func readPersonBindings(in context: ModelContext) -> PersonRecipientBindings {
        let key = PeopleDecisionKeys.recipientBindings
        guard let row = try? context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == key })).first,
              let data = LibraryDecisions.decode(row.value) as? Data else { return PersonRecipientBindings() }
        return PersonBindingStore.decodePayload(data)
    }

    private static func parseBool(_ raw: String, name: String) throws -> Bool {
        guard raw == "true" || raw == "false" else { throw SharingLabError.refused("\(name) is true or false, not \(raw)") }
        return raw == "true"
    }

    private static func parseDailyRecipients(_ raw: String) throws -> [DailyRecipient] {
        var recipients: [DailyRecipient] = []
        for token in raw.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespacesAndNewlines) }) where !token.isEmpty {
            if token == "couple" { recipients.append(.couple) }
            else if token.hasPrefix("circle:"), !token.dropFirst("circle:".count).isEmpty { recipients.append(.circle(id: String(token.dropFirst("circle:".count)))) }
            else { throw SharingLabError.refused("target must be couple or circle:<id>, not \(token)") }
        }
        guard !recipients.isEmpty else { throw SharingLabError.refused("missing target recipient") }
        return recipients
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
        guard let memoryID = NoteApplier.writeOwnWords(text, on: item, context: context) else {
            throw SharingLabError.refused("empty memory")
        }
        try context.save()
        if sharing.phonePushOnly {
            sharing.notePhoneSave(saved: [SyncRecordKey(.memory, memoryID)], deleted: [])
        }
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

    private func setFavorite(photoID: String, isFavorite: Bool) throws {
        let context = container.mainContext
        let id = photoID
        guard let item = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })).first else {
            throw SharingLabError.notFound("photo \(photoID)")
        }
        item.setFavorite(isFavorite, accountID: MomentsAccount.localID, context: context)
        try context.save()
    }

    private func deletePhoto(photoID: String) throws {
        let context = container.mainContext
        let id = photoID
        guard let item = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == id })).first else {
            throw SharingLabError.notFound("photo \(photoID)")
        }
        context.delete(item)
        try context.save()
    }

    private func isPartnerSharedTrip(_ trip: Trip) -> Bool {
        sharing.phase == .shared(isOwner: false)
            && (sharing.syncedSharedTripIDs.contains(trip.id) || trip.items.contains { !SyncModelCoding.isOwnPhoto($0) })
    }

    private func writePhonePhoto(
        id: String, trip: Trip, date: Date, hue: Double, lat: Double, lon: Double, title: String, in context: ModelContext
    ) throws -> (item: MediaItem, keys: Set<SyncRecordKey>) {
        let zone = TimeZone(identifier: "UTC") ?? .gmt
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        let file = originals.appending(path: "\(id).jpg")
        try Self.writeImage(to: file, hue: hue)
        let raw = try Data(contentsOf: file)
        _ = try previews?.write(SharedPreview.render(imageData: raw)?.data ?? raw, mediaID: id)
        let item = MediaItem(
            id: id, captureDate: date, latitude: lat, longitude: lon, kind: .photo,
            width: 1_200, height: 800, source: .file, title: title, tripID: trip.id,
            updatedBy: MomentsAccount.localID,
            originalBookmarkData: Data((OriginalMediaBookmark.pathFallbackPrefix + file.path).utf8),
            originalFileName: file.lastPathComponent,
            localDayKey: ImportOrganizer.localDayKey(for: date, in: zone),
            importedAt: .now, timeZoneIdentifier: zone.identifier
        )
        item.ownerAccountID = MomentsAccount.localID
        context.insert(item)
        trip.items.append(item)
        return (item, [SyncRecordKey(.mediaItem, item.id), SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: item.id))])
    }

    private func phoneCreatePrivateChapter(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let tripID = try command.argument("trip"), name = try command.argument("name")
        let photosRaw = command.args["photos"] ?? "2"
        guard let photoCount = Int(photosRaw), (1...10).contains(photoCount) else {
            throw SharingLabError.refused("photos must be 1...10, not \(photosRaw)")
        }
        let tripIndex = Int(command.args["index"] ?? "0") ?? 0, context = container.mainContext
        guard try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == tripID })).isEmpty else {
            throw SharingLabError.refused("trip \(tripID) already exists")
        }
        let start = Date(timeIntervalSince1970: 1_714_550_400).addingTimeInterval(Double(tripIndex) * 7 * 86_400)
        let trip = Trip(id: tripID, name: name, startDate: start, endDate: start.addingTimeInterval(Double(photoCount) * 3_600),
                        updatedBy: MomentsAccount.localID, overrideName: name, confirmedAt: .now)
        context.insert(trip)
        var savedKeys: Set<SyncRecordKey> = [SyncRecordKey(.trip, trip.id)]
        var firstItem: MediaItem?
        for idx in 0..<photoCount {
            let built = try writePhonePhoto(
                id: "\(tripID)-p\(idx)", trip: trip, date: start.addingTimeInterval(Double(idx) * 3_600),
                hue: Double((tripIndex * 5 + idx) % 12) / 12,
                lat: 0.01 * Double(tripIndex + 1), lon: 0.001 * Double(idx + 1),
                title: "Phone lab photo \(idx + 1)", in: context
            )
            firstItem = firstItem ?? built.item
            savedKeys.formUnion(built.keys)
        }
        if let text = command.args["memory"]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
           let firstItem, let memoryID = NoteApplier.writeOwnWords(text, on: firstItem, context: context) {
            savedKeys.insert(SyncRecordKey(.memory, memoryID))
        }
        try context.save()
        sharing.notePhoneSave(saved: savedKeys, deleted: [])
        return snapshot()
    }

    private func phoneAddMediaToTrip(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let tripID = try command.argument("trip"), photoID = try command.argument("photo")
        let hue = command.args["hue"].flatMap(Double.init) ?? 0.65, context = container.mainContext
        guard let trip = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == tripID })).first else {
            throw SharingLabError.notFound("trip \(tripID)")
        }
        guard try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })).isEmpty else {
            throw SharingLabError.refused("photo \(photoID) already exists")
        }
        let date = (trip.endDate ?? .now).addingTimeInterval(3_600)
        let built = try writePhonePhoto(id: photoID, trip: trip, date: date, hue: hue, lat: 0.015, lon: 0.009, title: "Phone lab added photo", in: context)
        var savedKeys = built.keys
        if !isPartnerSharedTrip(trip) {
            trip.endDate = date; trip.updatedAt = .now; trip.updatedBy = MomentsAccount.localID
            savedKeys.insert(SyncRecordKey(.trip, trip.id))
        }
        if let text = command.args["memory"]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
           let memoryID = NoteApplier.writeOwnWords(text, on: built.item, context: context) {
            savedKeys.insert(SyncRecordKey(.memory, memoryID))
        }
        try context.save()
        sharing.notePhoneSave(saved: savedKeys, deleted: [])
        return snapshot()
    }

    private func phoneRenameTrip(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let tripID = try command.argument("trip"), name = try command.argument("name"), context = container.mainContext
        guard let trip = try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == tripID })).first else {
            throw SharingLabError.notFound("trip \(tripID)")
        }
        // Q3 (12-18): owner alone renames a shared chapter's real title; partner is refused.
        if isPartnerSharedTrip(trip) { throw SharingLabError.refused("partner cannot rename shared trip \(tripID)") }
        trip.overrideName = name; trip.updatedAt = .now; trip.updatedBy = MomentsAccount.localID
        try context.save()
        sharing.notePhoneSave(saved: [SyncRecordKey(.trip, trip.id)], deleted: [])
        return snapshot()
    }

    private func phoneLocalDeleteMedia(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let photoID = try command.argument("photo"), context = container.mainContext
        guard let item = try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })).first else {
            throw SharingLabError.notFound("photo \(photoID)")
        }
        context.delete(item)
        previews?.remove(mediaID: photoID)
        try context.save()
        sharing.notePhoneSave(saved: [], deleted: [
            SyncRecordKey(.mediaItem, photoID), SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: photoID)),
        ])
        return snapshot()
    }

    /// Seeds synthetic own-zone-only records (a person with a synthetic face
    /// crop and avatar, a people group, and a known place near 0,0) attached
    /// to an existing photo so the `own-zone-mac-iphone` scenario can verify
    /// encrypted own-zone sync and zero leakage into `moments-shared`.
    private func seedOwnZone(_ command: SharingLabCommand) throws -> [String: SharingLabValue] {
        let photoID = try command.argument("photo")
        let personID = (try? command.argument("person")) ?? "lab-person-1"
        let personName = (try? command.argument("personName")) ?? "Lab Person 1"
        let groupID = (try? command.argument("group")) ?? "lab-group-1"
        let groupName = (try? command.argument("groupName")) ?? "Lab Family"
        let placeID = (try? command.argument("knownPlace")) ?? "lab-home"
        let placeName = (try? command.argument("knownPlaceName")) ?? "Lab Home"

        let context = container.mainContext
        guard try context.fetch(FetchDescriptor<MediaItem>(predicate: #Predicate { $0.id == photoID })).first != nil else {
            throw SharingLabError.notFound("photo \(photoID)")
        }

        let person: Person
        if let existing = try context.fetch(FetchDescriptor<Person>(predicate: #Predicate { $0.id == personID })).first {
            person = existing
            person.name = personName
            person.hidden = false
            person.updatedAt = .now
        } else {
            person = Person(id: personID, name: personName, hidden: false, createdAt: .now, updatedAt: .now)
            context.insert(person)
        }

        let cropURL = originals.appending(path: "\(personID)-crop.jpg")
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        try Self.writeImage(to: cropURL, hue: 0.35)
        let cropData = try Data(contentsOf: cropURL)
        let faceID = "\(personID)-face-\(photoID)"
        if try context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.id == faceID })).first == nil {
            let face = FaceObservation(
                id: faceID,
                mediaID: photoID,
                rect: (x: 0.25, y: 0.25, w: 0.4, h: 0.4),
                embedding: Data(),
                cropData: cropData,
                quality: 0.95,
                personID: personID,
                confirmed: true,
                assignmentSource: "manual"
            )
            context.insert(face)
        }
        if let rendered = PersonAvatarFiles.renderAvatar(fromCropData: cropData) {
            _ = try avatars?.write(rendered.data, personID: personID)
        }

        let now = Date.now
        try upsertDecision(key: PeopleDecisionKeys.relations, value: [personID: PersonRelation.kind(.partner).storedValue], now: now, in: context)
        try upsertDecision(key: PeopleDecisionKeys.keyFaces, value: [personID: faceID], now: now, in: context)
        let groupsData = try JSONEncoder().encode([PeopleGroup(id: groupID, name: groupName)])
        let membersData = try JSONEncoder().encode([groupID: [personID]])
        try upsertDecision(key: PeopleDecisionKeys.groups, value: groupsData, now: now, in: context)
        try upsertDecision(key: PeopleDecisionKeys.groupMembers, value: membersData, now: now, in: context)
        try upsertDecision(key: PeopleDecisionKeys.groupsSeeded, value: true, now: now, in: context)

        var book = KnownPlaceBook()
        book.places = [
            KnownPlace(
                id: placeID,
                name: placeName,
                role: .home,
                centre: GeoPoint(latitude: 0.02, longitude: 0.02),
                addedAt: now
            )
        ]
        try upsertDecision(key: KnownPlaceStore.key, value: book.encoded(), now: now, in: context)

        try context.save()
        return snapshot()
    }

    private func upsertDecision(key: String, value: Any, now: Date, in context: ModelContext) throws {
        guard let encoded = LibraryDecisions.encode(value) else {
            throw SharingLabError.refused("could not encode decision \(key)")
        }
        if let existing = try context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == key })).first {
            existing.value = encoded
            existing.updatedAt = now
        } else {
            context.insert(LocalDecision(key: key, value: encoded, updatedAt: now))
        }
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
