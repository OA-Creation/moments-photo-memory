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

    override func tearDown() {
        container = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
        super.tearDown()
    }

    private func makeRemote(environment: String = "none") throws -> SharingLabRemote {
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
            environment: { () -> String in environment }
        )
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
            let ops: [String] = ["invite", "accept", "sync", "shareTrip", "unshareTrip", "stopSharing", "leave", "wipeCloud", "pretendStorageFull", "retryStorage", "pass"]
            for op in ops {
                do {
                    _ = try await run(remote, op, ["account": "x", "trips": "t", "url": "https://example.invalid", "trip": "t", "full": "true"])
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

    func testTheFolderComesFromAnAbsolutePathArgument() {
        XCTAssertEqual(SharingLab.folder(arguments: ["Moments", "-MomentsSharingLab", "/tmp/lab"])?.path, "/tmp/lab")
        XCTAssertNil(SharingLab.folder(arguments: ["Moments", "-MomentsSharingLab", "relative"]))
        XCTAssertNil(SharingLab.folder(arguments: ["Moments", "-MomentsSharingLab"]))
        XCTAssertNil(SharingLab.folder(arguments: ["Moments"]))
    }
}
