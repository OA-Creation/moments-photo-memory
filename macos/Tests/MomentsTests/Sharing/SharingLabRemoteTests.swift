import CloudKit
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The sharing lab's commands on this Mac, without iCloud: seeding synthetic
/// trips with real image files, writing a memory, renaming a trip, reading
/// the snapshot, and refusing every iCloud step in a build that is not
/// development-signed. In-memory store and a temporary folder only.
@MainActor
final class SharingLabRemoteTests: XCTestCase {
    /// Held for the whole test: a ModelContext whose container is released crashes.
    private var container: ModelContainer?
    private var folder: URL?
    private var libraryFolder: URL?

    override func tearDown() {
        container = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
        if let libraryFolder { try? FileManager.default.removeItem(at: libraryFolder) }
        folder = nil
        libraryFolder = nil
        super.tearDown()
    }

    private func makeRemote(environment: String = "none", library: LibraryLocation? = nil) throws -> SharingLabRemote {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "lab-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder
        return SharingLabRemote(
            mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox")),
            sharing: SharingController(),
            container: container,
            originals: folder.appending(path: "originals"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            environment: { () -> String in environment },
            library: library
        )
    }

    /// A library on disk in a temporary folder, with one synthetic photo.
    private func makeLibrary() throws -> LibraryLocation {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "lab-library-\(UUID().uuidString)", directoryHint: .isDirectory)
        libraryFolder = folder
        let library = LibraryLocation(
            storeURL: folder.appending(path: "library/Moments.store"),
            correctionLogURL: folder.appending(path: "library/trip-corrections.jsonl")
        )
        try FileManager.default.createDirectory(at: library.folder, withIntermediateDirectories: true)
        let store: ModelContainer = try MomentsPersistence.makeContainer(url: library.storeURL)
        store.mainContext.insert(MediaItem(id: "synthetic-lab-photo"))
        try store.mainContext.save()
        return library
    }

    private func run(_ remote: SharingLabRemote, _ op: String, _ args: [String: String] = [:]) async throws -> [String: SharingLabValue] {
        try await remote.perform(SharingLabCommand(id: "1", op: op, args: args))
    }

    private func trips(_ result: [String: SharingLabValue]) -> [[String: SharingLabValue]] {
        guard case .array(let values)? = result["trips"] else { return [] }
        return values.compactMap { (value: SharingLabValue) -> [String: SharingLabValue]? in
            if case .object(let object) = value { return object }
            return nil
        }
    }

    private let seedArgs: [String: String] = [
        "trips": #"[{"id":"lab-trip-1","name":"Lab Trip 1","photos":3},{"id":"lab-trip-2","name":"Lab Trip 2","photos":2}]"#,
    ]

    func testSeedMakesTripsOfPhotosWithRealFilesOnce() async throws {
        let remote: SharingLabRemote = try makeRemote()
        let first: [String: SharingLabValue] = try await run(remote, "seed", seedArgs)
        let seeded: [[String: SharingLabValue]] = trips(first)
        let ids: [SharingLabValue?] = seeded.map { (trip: [String: SharingLabValue]) -> SharingLabValue? in trip["id"] }
        XCTAssertEqual(ids, [.string("lab-trip-1"), .string("lab-trip-2")])
        XCTAssertEqual(seeded.first?["name"], .string("Lab Trip 1"))
        XCTAssertEqual(seeded.first?["photos"], .array([.string("lab-trip-1-p0"), .string("lab-trip-1-p1"), .string("lab-trip-1-p2")]))
        XCTAssertEqual(seeded.first?["fromPartner"], .int(0))

        // Each photo has a decodable JPEG behind its bookmark.
        let context = ModelContext(try XCTUnwrap(container))
        let items: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 5)
        for item in items {
            let bookmark: Data = try XCTUnwrap(item.originalBookmarkData)
            let url: URL = try OriginalMediaBookmark.resolve(bookmark).url
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil), item.id)
            XCTAssertEqual(item.tripID, item.trip?.id)
            XCTAssertNotNil(item.localDayKey)
        }

        // Seeding again leaves what is there.
        let again: [String: SharingLabValue] = try await run(remote, "seed", seedArgs)
        XCTAssertEqual(trips(again).count, 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MediaItem>()).count, 5)
    }

    func testMemoryAndRenameShowInTheSnapshot() async throws {
        let remote: SharingLabRemote = try makeRemote()
        _ = try await run(remote, "seed", seedArgs)
        _ = try await run(remote, "writeMemory", ["photo": "lab-trip-1-p1", "text": "Synthetic lab memory"])
        let renamed: [String: SharingLabValue] = try await run(remote, "renameTrip", ["trip": "lab-trip-1", "name": "Lab Trip 1 renamed"])
        XCTAssertEqual(trips(renamed).first?["name"], .string("Lab Trip 1 renamed"))
        guard case .array(let memories)? = renamed["memories"] else { return XCTFail("no memories") }
        XCTAssertEqual(memories.count, 1)
        guard case .object(let memory)? = memories.first else { return XCTFail("not an object") }
        XCTAssertEqual(memory["photo"], .string("lab-trip-1-p1"))
        XCTAssertEqual(memory["text"], .string("Synthetic lab memory"))
        XCTAssertEqual(memory["mine"], .bool(true))
    }

    /// The restore step: a backup of the library as it is now, then the
    /// restore asked for as Settings asks for it, carried out when the
    /// helper starts the app again. Only a backup in the library's own
    /// folder can be named. The status says whether sync is catching up.
    func testTheLabBacksUpTheLibraryAndAsksForItsRestore() async throws {
        let library: LibraryLocation = try makeLibrary()
        let remote: SharingLabRemote = try makeRemote(library: library)
        let made: [String: SharingLabValue] = try await run(remote, "backup")
        guard case .string(let name)? = made["backup"] else { return XCTFail("no backup name") }
        XCTAssertEqual(LibraryBackup.list(location: library).map(\.folderName), [name])
        XCTAssertFalse(LibraryBackup.hasPendingRestore(location: library))

        for wrong in ["synthetic-missing", "../\(name)", "/\(name)"] {
            do {
                _ = try await run(remote, "restoreBackup", ["backup": wrong])
                XCTFail("\(wrong) should be refused")
            } catch let error as SharingLabError {
                XCTAssertEqual(error, .notFound("backup \(wrong)"))
            }
        }
        XCTAssertFalse(LibraryBackup.hasPendingRestore(location: library))

        let asked: [String: SharingLabValue] = try await run(remote, "restoreBackup", ["backup": name])
        XCTAssertEqual(asked["restorePending"], .bool(true))
        XCTAssertTrue(LibraryBackup.hasPendingRestore(location: library))
        guard case .object(let sync)? = asked["sync"] else { return XCTFail("no sync status") }
        XCTAssertEqual(sync["catchingUp"], .bool(false))
    }

    /// After the relaunch the script reads whether the restore ran.
    func testTheStatusReportsTheLastRestore() {
        XCTAssertEqual(SharingLabRemote.restoreValue(nil), .null)
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let restored: SharingLabValue = SharingLabRemote.restoreValue(BackupRestoreNotice(restoredBackupDate: date, failure: nil))
        XCTAssertEqual(restored, .object(["backupDate": .string(ISO8601DateFormatter().string(from: date)), "failure": .null]))
        let failed: SharingLabValue = SharingLabRemote.restoreValue(BackupRestoreNotice(restoredBackupDate: nil, failure: "synthetic failure"))
        XCTAssertEqual(failed, .object(["backupDate": .null, "failure": .string("synthetic failure")]))
    }

    func testWithoutALibraryTheBackupStepsAreRefused() async throws {
        let remote: SharingLabRemote = try makeRemote()
        for op in ["backup", "restoreBackup"] {
            do {
                _ = try await run(remote, op, ["backup": "synthetic"])
                XCTFail("\(op) should be refused")
            } catch let error as SharingLabError {
                XCTAssertEqual(error, .refused("this Mac has no library folder"))
            }
        }
    }

    func testUnknownPhotosAndOperationsAreErrors() async throws {
        let remote: SharingLabRemote = try makeRemote()
        do {
            _ = try await run(remote, "writeMemory", ["photo": "nope", "text": "x"])
            XCTFail("expected an error")
        } catch let error as SharingLabError {
            XCTAssertEqual(error, .notFound("photo nope"))
        }
        do {
            _ = try await run(remote, "fly")
            XCTFail("expected an error")
        } catch let error as SharingLabError {
            XCTAssertEqual(error, .unknownOperation("fly"))
        }
    }

    /// Every step that would reach iCloud is refused unless the build is
    /// signed for the development environment, so the lab never reaches the
    /// production data.
    func testICloudStepsAreRefusedOutsideTheDevelopmentEnvironment() async throws {
        for environment in ["none", "production"] {
            let remote: SharingLabRemote = try makeRemote(environment: environment)
            let ops: [String] = ["invite", "accept", "sync", "shareTrip", "unshareTrip", "stopSharing", "leave", "wipeCloud", "pretendStorageFull", "retryStorage", "pass", "pretendOffline", "refuseExit", "leavePrompt", "unsent"]
            let args: [String: String] = ["account": "x", "trips": "t", "url": "https://example.invalid", "trip": "t", "full": "true", "offline": "true", "sendFirst": "true"]
            for op in ops {
                do {
                    _ = try await run(remote, op, args)
                    XCTFail("\(op) should be refused in \(environment)")
                } catch let error as SharingLabError {
                    guard case .refused(let why) = error else { return XCTFail("\(op): \(error)") }
                    XCTAssertTrue(why.contains(environment), why)
                }
            }
            let status: [String: SharingLabValue] = try await run(remote, "ping")
            XCTAssertEqual(status["environment"], .string(environment))
        }
    }

    /// The "iCloud is full" switch acts on the sync engine, so it needs a
    /// share; without one it says so. The status says whether this Mac
    /// shows iCloud as full.
    func testTheStorageFullSwitchNeedsASyncingMac() async throws {
        let remote: SharingLabRemote = try makeRemote(environment: "development")
        let cases: [(op: String, args: [String: String], expected: String)] = [
            ("pretendStorageFull", ["full": "true"], "not syncing"),
            ("pretendStorageFull", ["full": "false"], "not syncing"),
            ("retryStorage", [:], "not syncing"),
            ("pretendStorageFull", ["full": "maybe"], "true or false"),
        ]
        for item in cases {
            do {
                _ = try await run(remote, item.op, item.args)
                XCTFail("\(item.op) \(item.args) should be refused")
            } catch let error as SharingLabError {
                guard case .refused(let why) = error else { return XCTFail("\(item.op): \(error)") }
                XCTAssertTrue(why.contains(item.expected), why)
            }
        }
        let status: [String: SharingLabValue] = try await run(remote, "ping")
        guard case .object(let sync)? = status["sync"] else { return XCTFail("no sync in \(status)") }
        XCTAssertEqual(sync["storageFull"], .bool(false))
    }

    /// Every answer names the app's process: the script reads this app's
    /// lines from the system log by it.
    func testAnswersNameTheProcess() async throws {
        let remote: SharingLabRemote = try makeRemote(environment: "development")
        let status: [String: SharingLabValue] = try await run(remote, "ping")
        let pid: Int = Int(ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(status["pid"], .int(pid))
    }

    /// The "no connection" and "iCloud refuses" switches act on syncing, so
    /// they need a share; turning "no connection" off never refuses. A value
    /// that is not true or false says so. With no share there is nothing to
    /// ask about before leaving, and no reason to stay.
    func testTheExitSwitchesNeedASyncingMac() async throws {
        let remote: SharingLabRemote = try makeRemote(environment: "development")
        let cases: [(op: String, args: [String: String], expected: String)] = [
            ("pretendOffline", ["offline": "true"], "not syncing"),
            ("refuseExit", [:], "not syncing"),
            ("pretendOffline", ["offline": "maybe"], "true or false"),
            ("pretendOffline", [:], "offline"),
            ("leave", ["sendFirst": "maybe"], "true or false"),
        ]
        for item in cases {
            do {
                _ = try await run(remote, item.op, item.args)
                XCTFail("\(item.op) \(item.args) should be refused")
            } catch let error as SharingLabError {
                let why: String
                switch error {
                case .refused(let message): why = message
                case .missingArgument(let name): why = name
                default: return XCTFail("\(item.op): \(error)")
                }
                XCTAssertTrue(why.contains(item.expected), why)
            }
        }
        let off: [String: SharingLabValue] = try await run(remote, "pretendOffline", ["offline": "false"])
        XCTAssertEqual(off["offline"], .bool(false))
        XCTAssertEqual(off["exitProblem"], .null)
        let prompt: [String: SharingLabValue] = try await run(remote, "leavePrompt")
        XCTAssertEqual(prompt["unsent"], .int(0))
        let unsent: [String: SharingLabValue] = try await run(remote, "unsent")
        XCTAssertEqual(unsent["engines"], .array([]), "no engine runs: the script must not read this as all sent")
    }

    /// The log and the lab's report say which errors are inside a partial failure.
    func testAPartialFailureNamesTheCodesInside() {
        let gone = NSError(domain: "CKErrorDomain", code: 26)
        let busy = NSError(domain: "CKErrorDomain", code: 6)
        let partial = NSError(domain: "CKErrorDomain", code: 2, userInfo: ["CKPartialErrors": ["a": gone, "b": busy, "c": gone] as [AnyHashable: Any]])
        let inner = CloudSyncEngine.labInnerFailures(of: partial)
        XCTAssertEqual(inner.map(\.code), [26, 6])
        XCTAssertEqual(inner.map(\.count), [2, 1])
        XCTAssertTrue(CloudSyncEngine.labInnerFailures(of: gone).isEmpty)
    }

    /// The script reads why the last try to leave kept this Mac in the share.
    func testTheReasonsToStayInTheShareHaveTheScriptsNames() {
        XCTAssertEqual(SharingLabRemote.exitProblemName(.offline), "offline")
        XCTAssertEqual(SharingLabRemote.exitProblemName(.refused), "refused")
        XCTAssertEqual(SharingLabRemote.exitProblemName(.unsent(3)), "unsent:3")
    }

    /// Sharing a trip changes nothing on a Mac that does not own the share;
    /// the lab says so at once instead of the script waiting it out.
    func testSharingATripThatChangesNothingIsAnError() async throws {
        let remote: SharingLabRemote = try makeRemote(environment: "development")
        do {
            _ = try await run(remote, "shareTrip", ["trip": "lab-trip-1"])
            XCTFail("expected an error")
        } catch let error as SharingLabError {
            guard case .refused(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("changed nothing"), why)
        }
    }

    /// The app saves its own log into the mailbox for the report, in any
    /// environment (it reaches nothing outside this Mac). The diagnostics
    /// journal is always in it; the system log only where macOS lets this
    /// user read it (a standard user on some versions may not), and the
    /// file says which.
    func testTheAppSavesItsOwnLogIntoTheMailbox() async throws {
        let remote: SharingLabRemote = try makeRemote()
        MomentsLog.notice(.sharing, "lab-log-test")
        let result: [String: SharingLabValue] = try await run(remote, "saveLog", ["minutes": "5"])
        XCTAssertNotNil(result["lines"])
        let folder: URL = try XCTUnwrap(self.folder)
        let file: URL = folder.appending(path: "mailbox/logs/app.log")
        let text: String = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("lab-log-test"), text)
        if result["systemLog"] == .string("read") {
            XCTAssertTrue(text.contains("# System log of this process"), text)
        } else {
            XCTAssertEqual(result["systemLog"], .string("unavailable"))
            XCTAssertTrue(text.contains("# The system log could not be read here"), text)
        }
    }

    /// A helper from before helpers updated themselves is restarted by the
    /// build it starts, only when the mailbox asks and only in a lab user.
    func testTheBuildRestartsAnOlderHelperWhenTheMailboxAsks() throws {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "lab-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker: URL = folder.appending(path: "restart-helper")
        var runs: [[String]] = []
        let record: (String, [String]) -> Void = { (path: String, arguments: [String]) in runs.append([path] + arguments) }

        SharingLab.restartHelperIfAsked(folder: folder, isLabUser: true, run: record)
        XCTAssertEqual(runs.count, 0)
        try Data().write(to: marker)
        SharingLab.restartHelperIfAsked(folder: folder, isLabUser: false, run: record)
        XCTAssertEqual(runs.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        SharingLab.restartHelperIfAsked(folder: folder, isLabUser: true, run: record)
        XCTAssertEqual(runs.first?.prefix(3).map { (part: String) -> String in part }, ["/bin/launchctl", "kickstart", "-k"])
        XCTAssertEqual(runs.first?.last?.hasSuffix("/com.momentsphotomemory.sharing-lab-helper"), true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTheEnvironmentIsReadFromTheEntitlements() {
        func environment(_ values: [String: Any]) -> String {
            SharingLab.cloudEnvironment(entitlement: { (key: String) -> Any? in values[key] })
        }
        let containers: [String] = ["iCloud.com.momentsphotomemory.Moments"]
        XCTAssertEqual(environment([:]), "none")
        XCTAssertEqual(environment(["com.apple.developer.aps-environment": "development"]), "none")
        XCTAssertEqual(environment(["com.apple.developer.icloud-container-identifiers": containers]), "development")
        XCTAssertEqual(environment([
            "com.apple.developer.icloud-container-identifiers": containers,
            "com.apple.developer.aps-environment": "development",
        ]), "development")
        XCTAssertEqual(environment([
            "com.apple.developer.icloud-container-identifiers": containers,
            "com.apple.developer.aps-environment": "production",
        ]), "production")
        // The explicit key wins (Developer ID builds carry it).
        XCTAssertEqual(environment([
            "com.apple.developer.icloud-container-identifiers": containers,
            "com.apple.developer.aps-environment": "development",
            "com.apple.developer.icloud-container-environment": "Production",
        ]), "production")
        XCTAssertEqual(environment([
            "com.apple.developer.icloud-container-identifiers": containers,
            "com.apple.developer.icloud-container-environment": ["Development"],
        ]), "development")
    }

    /// The lab writes synthetic trips into the library, so it starts only
    /// in a user set aside for it and never in a production-signed build.
    func testTheLabStartsOnlyInAUserSetAsideOutsideProduction() {
        XCTAssertNil(SharingLab.refusal(environment: "development", isSetAside: true))
        XCTAssertNil(SharingLab.refusal(environment: "none", isSetAside: true))
        XCTAssertNotNil(SharingLab.refusal(environment: "development", isSetAside: false))
        XCTAssertNotNil(SharingLab.refusal(environment: "production", isSetAside: true))
        XCTAssertNotNil(SharingLab.refusal(environment: "production", isSetAside: false))
        // The mark is where the helper's installer leaves it.
        XCTAssertTrue(SharingLab.labUserMark.path.hasSuffix("Library/Application Support/Moments Sharing Lab/lab-user"))
    }

    /// The partner's own trip (index 11) takes another week, place and
    /// colours than the owner's trips, so her photos are no copies of his.
    func testATripIndexMovesTheSeededPhotos() async throws {
        let remote: SharingLabRemote = try makeRemote()
        let trips: String = #"[{"id":"a","name":"A","photos":3},{"id":"b","name":"B","photos":1,"index":11}]"#
        _ = try await run(remote, "seed", ["trips": trips])
        let context = ModelContext(try XCTUnwrap(container))
        let items: [MediaItem] = try context.fetch(FetchDescriptor<MediaItem>())
        let a: MediaItem = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.id == "a-p0" })
        let b: MediaItem = try XCTUnwrap(items.first { (item: MediaItem) -> Bool in item.id == "b-p0" })
        let aDate: Date = try XCTUnwrap(a.captureDate)
        let bDate: Date = try XCTUnwrap(b.captureDate)
        XCTAssertEqual(bDate.timeIntervalSince(aDate), 11 * 7 * 86_400, accuracy: 1)
        XCTAssertNotEqual(a.latitude, b.latitude)
        let original: (MediaItem) throws -> Data = { (item: MediaItem) throws -> Data in
            let bookmark: Data = try XCTUnwrap(item.originalBookmarkData)
            return try Data(contentsOf: OriginalMediaBookmark.resolve(bookmark).url)
        }
        let partnerPhoto: Data = try original(b)
        for item in items where item.id.hasPrefix("a-") {
            XCTAssertNotEqual(try original(item), partnerPhoto, item.id)
        }
    }

    /// The owner's Mac reads the share again when a fetch brings the share
    /// record of its own zone.
    func testOnlyTheZonesShareRecordCountsAsTheShare() {
        let ours = CKRecordZone.ID(zoneName: SharingController.zoneName, ownerName: CKCurrentUserDefaultName)
        let other = CKRecordZone.ID(zoneName: "elsewhere", ownerName: CKCurrentUserDefaultName)
        XCTAssertTrue(CloudSyncEngine.isShare(recordType: CKRecord.SystemType.share, zoneID: ours, of: ours))
        XCTAssertFalse(CloudSyncEngine.isShare(recordType: CKRecord.SystemType.share, zoneID: other, of: ours))
        XCTAssertFalse(CloudSyncEngine.isShare(recordType: "Trip", zoneID: ours, of: ours))
    }

    /// After a restore the partner's Mac asks whether the share is still
    /// there: only an answer that says it is gone ends sharing, never being
    /// offline or iCloud being busy.
    func testOnlyAGoneZoneOrShareEndsSharingAfterARestore() {
        XCTAssertTrue(SharingController.meansShareIsGone(.zoneNotFound))
        XCTAssertTrue(SharingController.meansShareIsGone(.unknownItem))
        XCTAssertTrue(SharingController.meansShareIsGone(.userDeletedZone))
        for code: CKError.Code in [.networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .notAuthenticated, .zoneBusy] {
            XCTAssertFalse(SharingController.meansShareIsGone(code), "\(code)")
        }
    }

    /// Leaving or ending the share forgets this Mac's sync state only when
    /// iCloud says the share or zone is gone (review item 9). No connection
    /// reads as offline; anything else, also an answer that may have been
    /// lost on the way, keeps both Macs as they were. A partial failure
    /// reads as the error inside it.
    func testOnlyAGoneShareLetsLeavingForgetSyncState() {
        let cases: [(code: CKError.Code, answer: ShareExit.Answer)] = [
            (.zoneNotFound, .done), (.unknownItem, .done), (.userDeletedZone, .done),
            (.networkUnavailable, .offline), (.networkFailure, .offline),
            (.serverResponseLost, .refused), (.serviceUnavailable, .refused), (.requestRateLimited, .refused),
            (.zoneBusy, .refused), (.notAuthenticated, .refused), (.permissionFailure, .refused), (.quotaExceeded, .refused),
        ]
        for item in cases {
            XCTAssertEqual(SharingController.exitAnswer(for: CKError(item.code)), item.answer, "\(item.code)")
            let inside: [CKRecord.ID: CKError] = [CKRecord.ID(recordName: "synthetic"): CKError(item.code)]
            let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: inside])
            XCTAssertEqual(SharingController.exitAnswer(for: partial), item.answer, "partial failure with \(item.code)")
        }
        XCTAssertEqual(SharingController.exitAnswer(for: SharingError.notReady), .refused)
        XCTAssertTrue(SharingController.meansOffline(.networkUnavailable))
        XCTAssertTrue(SharingController.meansOffline(.networkFailure))
        XCTAssertFalse(SharingController.meansOffline(.serverResponseLost))
    }

    func testTheFolderComesFromAnAbsolutePathArgument() {
        XCTAssertEqual(SharingLab.folder(arguments: ["Moments", "-MomentsSharingLab", "/tmp/lab"])?.path, "/tmp/lab")
        XCTAssertNil(SharingLab.folder(arguments: ["Moments", "-MomentsSharingLab", "relative"]))
        XCTAssertNil(SharingLab.folder(arguments: ["Moments", "-MomentsSharingLab"]))
        XCTAssertNil(SharingLab.folder(arguments: ["Moments"]))
    }

    func testPhonePushOnlyArgumentRequiresLabFolder() {
        XCTAssertTrue(SharingLab.isPhonePushOnly(arguments: ["Moments", "-MomentsSharingLab", "/tmp/lab", "-MomentsPhonePushOnly"]))
        XCTAssertFalse(SharingLab.isPhonePushOnly(arguments: ["Moments", "-MomentsPhonePushOnly"]))
        XCTAssertFalse(SharingLab.isPhonePushOnly(arguments: ["Moments", "-MomentsSharingLab", "relative", "-MomentsPhonePushOnly"]))
        XCTAssertFalse(SharingLab.isPhonePushOnly(arguments: ["Moments", "-MomentsSharingLab", "/tmp/lab"]))
    }

    func testPhoneLabCommandsRequirePhonePushOnly() async throws {
        let remote: SharingLabRemote = try makeRemote(environment: "development")
        let status: [String: SharingLabValue] = try await run(remote, "ping")
        XCTAssertEqual(status["phonePushOnly"], .bool(false))
        let ops: [(String, [String: String])] = [
            ("phoneCreatePrivateChapter", ["trip": "t1", "name": "T1"]),
            ("phoneAddMediaToTrip", ["trip": "t1", "photo": "p1"]),
            ("phoneRenameTrip", ["trip": "t1", "name": "Renamed"]),
            ("phoneLocalDeleteMedia", ["photo": "p1"]),
        ]
        for (op, args) in ops {
            do {
                _ = try await run(remote, op, args)
                XCTFail("\(op) should require -MomentsPhonePushOnly")
            } catch let error as SharingLabError {
                guard case .refused(let why) = error else { return XCTFail("\(op): \(error)") }
                XCTAssertTrue(why.contains("-MomentsPhonePushOnly"), why)
            }
        }
    }

    func testPhoneLabCommandsCreateAddRenameDeleteAndQueueSaves() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "lab-phone-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder
        let sharing = SharingController(phonePushOnly: true)
        let previews = SharedPreviewFiles(folder: folder.appending(path: "previews"))
        let remote = SharingLabRemote(
            mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox")),
            sharing: sharing, container: container,
            originals: folder.appending(path: "originals"), previews: previews,
            environment: { "development" }
        )
        let ping: [String: SharingLabValue] = try await run(remote, "ping")
        XCTAssertEqual(ping["phonePushOnly"], .bool(true))

        let created = try await run(remote, "phoneCreatePrivateChapter", [
            "trip": "lab-phone-shared", "name": "Lab Phone Shared", "photos": "2", "memory": "Phone note",
        ])
        XCTAssertEqual(trips(created).first?["id"], .string("lab-phone-shared"))
        XCTAssertEqual(trips(created).first?["photos"], .array([.string("lab-phone-shared-p0"), .string("lab-phone-shared-p1")]))
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: "lab-phone-shared-p0")))
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: "lab-phone-shared-p1")))
        XCTAssertTrue(sharing.testPendingPhoneSavedKeys.contains(SyncRecordKey(.trip, "lab-phone-shared")))
        XCTAssertTrue(sharing.testPendingPhoneSavedKeys.contains(SyncRecordKey(.mediaItem, "lab-phone-shared-p0")))
        XCTAssertTrue(sharing.testPendingPhoneSavedKeys.contains(SyncRecordKey(.previewAsset, SharedPreview.recordID(mediaID: "lab-phone-shared-p0"))))

        let renamed = try await run(remote, "phoneRenameTrip", ["trip": "lab-phone-shared", "name": "Renamed On Phone"])
        XCTAssertEqual(trips(renamed).first?["name"], .string("Renamed On Phone"))

        let added = try await run(remote, "phoneAddMediaToTrip", ["trip": "lab-phone-shared", "photo": "lab-phone-shared-p2"])
        XCTAssertEqual(trips(added).first?["photos"], .array([.string("lab-phone-shared-p0"), .string("lab-phone-shared-p1"), .string("lab-phone-shared-p2")]))
        XCTAssertTrue(SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: "lab-phone-shared-p2")))
        XCTAssertTrue(sharing.testPendingPhoneSavedKeys.contains(SyncRecordKey(.mediaItem, "lab-phone-shared-p2")))

        let deleted = try await run(remote, "phoneLocalDeleteMedia", ["photo": "lab-phone-shared-p2"])
        XCTAssertEqual(trips(deleted).first?["photos"], .array([.string("lab-phone-shared-p0"), .string("lab-phone-shared-p1")]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previews.url(mediaID: "lab-phone-shared-p2").path))
        XCTAssertFalse(sharing.testPendingPhoneSavedKeys.contains(SyncRecordKey(.mediaItem, "lab-phone-shared-p2")))
    }

    func testPartnerPhoneRenameTripRefusedForSharedChapterQ3() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "lab-q3-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder
        let store = try SyncStateStore(folder: folder.appending(path: "sync"))
        var settings = SyncStateStore.Settings()
        settings.role = .participant
        settings.partnerAccountID = "owner-1"
        let sharing = SharingController(phonePushOnly: true)
        sharing.testConfigureAccountSwitchState(container: container, accountID: "partner-1", settingsStore: store, settings: settings)

        let sharedTrip = Trip(id: "lab-phone-shared", name: "Owner Real Title", overrideName: "Owner Real Title")
        let partnerPhoto = MediaItem(id: "lab-phone-shared-p0", tripID: sharedTrip.id)
        partnerPhoto.ownerAccountID = "owner-1"
        container.mainContext.insert(sharedTrip)
        container.mainContext.insert(partnerPhoto)
        sharedTrip.items.append(partnerPhoto)
        try container.mainContext.save()

        let remote = SharingLabRemote(
            mailbox: SharingLabMailbox(folder: folder.appending(path: "mailbox")),
            sharing: sharing, container: container,
            originals: folder.appending(path: "originals"),
            previews: SharedPreviewFiles(folder: folder.appending(path: "previews")),
            environment: { "development" }
        )
        do {
            _ = try await run(remote, "phoneRenameTrip", ["trip": "lab-phone-shared", "name": "Forbidden Partner Title"])
            XCTFail("partner must not rename shared chapter real title")
        } catch let error as SharingLabError {
            guard case .refused(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("partner cannot rename shared trip"), why)
        }
        XCTAssertEqual(sharedTrip.effectiveName, "Owner Real Title")

        // Partner can still rename her own private chapter.
        _ = try await run(remote, "phoneCreatePrivateChapter", ["trip": "partner-own", "name": "Partner Own", "photos": "1"])
        let renamedOwn = try await run(remote, "phoneRenameTrip", ["trip": "partner-own", "name": "Partner Own Renamed"])
        let ownTrip = trips(renamedOwn).first { $0["id"] == .string("partner-own") }
        XCTAssertEqual(ownTrip?["name"], .string("Partner Own Renamed"))
    }
}
