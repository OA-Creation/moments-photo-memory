import Darwin
import Foundation
import SwiftData
import XCTest
import MomentsCore
@testable import Moments

/// Photos imported from a disk image that was ejected afterwards, with the
/// image file left where it was, as someone who ejects one does. Moments
/// must not attach the image again when it reads a photo or checks the
/// folder: it reports the disk as not connected until it is back.
/// Hosted Mac only (needs `hdiutil`); the image is attached without
/// showing in Finder, and all files are synthetic.
@MainActor
final class EjectedDiskTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_767_225_600)

    func testAPhotoOnAnEjectedDiskImageIsNotAttachedAgain() throws {
        let disk = try SyntheticDiskImage(test: self)
        let photo = disk.volume.appendingPathComponent("Synthetic Trip/synthetic-on-disk.jpg")
        try FileManager.default.createDirectory(at: photo.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyntheticMediaFixture.writeJPEG(at: photo, date: date, marker: 41)
        let bookmark = try photo.bookmarkData()
        XCTAssertNoThrow(try OriginalMediaBookmark.resolve(bookmark))
        XCTAssertFalse(OriginalMediaBookmark.isOnDisconnectedDisk(bookmark))

        try disk.eject()
        XCTAssertThrowsError(try OriginalMediaBookmark.resolve(bookmark), "a photo on an ejected disk can't be read until the disk is back")
        XCTAssertFalse(disk.isAttached, "reading the photo attached the ejected disk image again")
        XCTAssertTrue(OriginalMediaBookmark.isOnDisconnectedDisk(bookmark))

        try disk.attach()
        let resolved = try OriginalMediaBookmark.resolve(bookmark).url
        XCTAssertEqual(resolved.lastPathComponent, "synthetic-on-disk.jpg")
        XCTAssertFalse(OriginalMediaBookmark.isOnDisconnectedDisk(bookmark))
    }

    func testAFolderOnAnEjectedDiskImageIsOnADiskThatIsNotConnected() async throws {
        let disk = try SyntheticDiskImage(test: self)
        let folder = disk.volume.appendingPathComponent("Synthetic Trip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("synthetic-a.jpg"), date: date, marker: 42)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("synthetic-b.jpg"), date: date.addingTimeInterval(60), marker: 43)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await makeImporter().importFolder(folder, container: container)
        XCTAssertEqual(FolderLocations.check(in: container), [])

        try disk.eject()
        let missing = FolderLocations.check(in: container)
        XCTAssertEqual(missing.map(\.name), ["Synthetic Trip"])
        XCTAssertEqual(missing.map(\.diskNotConnected), [true])
        // Thumbnails read the photos' own bookmarks: still nothing attached.
        let items = try ModelContext(container).fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertThrowsError(try OriginalMediaBookmark.resolve(try XCTUnwrap(item.originalBookmarkData)))
            XCTAssertTrue(OriginalMediaBookmark.isOnDisconnectedDisk(item.originalBookmarkData))
        }
        XCTAssertFalse(disk.isAttached, "checking the folder or its photos attached the ejected disk image again")

        try disk.attach()
        XCTAssertEqual(FolderLocations.check(in: container), [])
    }

    func testAFolderDeletedFromAConnectedDiskIsStillMissing() async throws {
        let disk = try SyntheticDiskImage(test: self)
        let folder = disk.volume.appendingPathComponent("Synthetic Gone", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try SyntheticMediaFixture.writeJPEG(at: folder.appendingPathComponent("synthetic-gone.jpg"), date: date, marker: 44)
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await makeImporter().importFolder(folder, container: container)

        try FileManager.default.removeItem(at: folder)
        let missing = FolderLocations.check(in: container)
        XCTAssertEqual(missing.map(\.name), ["Synthetic Gone"])
        XCTAssertEqual(missing.map(\.diskNotConnected), [false])
    }

    /// hdiutil now and then fails on a hosted Mac for a moment; the helper
    /// tries again and, when it gives up, says what hdiutil said.
    /// (A create over an existing file always fails, so it stands in for
    /// that moment here.)
    func testAFailedHdiutilStepIsTriedAgainAndSaysWhy() throws {
        let image = try SyntheticDiskImage.makeImageURL(test: self, filename: "synthetic-retry.dmg")
        let create: [String] = ["create", "-size", "1m", "-fs", "HFS+", "-volname", "Moments Retry", image.path]

        try Data("in the way".utf8).write(to: image)
        var triedAgain = 0
        try SyntheticDiskImage.run(create, beforeTryingAgain: {
            triedAgain += 1
            try SyntheticDiskImage.detachRemaining(image)
            try FileManager.default.removeItem(at: image)
        })
        XCTAssertEqual(triedAgain, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))

        XCTAssertThrowsError(try SyntheticDiskImage.run(create, attempts: 2, pause: 0)) { error in
            let message: String = error.localizedDescription
            XCTAssertTrue(message.contains("failed 2 times"), message)
            XCTAssertTrue(message.contains("create failed - "), "hdiutil's own reason is missing: \(message)")
        }
    }

    func testHungStepIsKilledWithoutWaitingForOutput() {
        let start = DispatchTime.now()
        XCTAssertThrowsError(try SyntheticDiskImage.runOnce(["10"], executable: "/bin/sleep", timeout: 0.2)) { error in
            XCTAssertTrue(error.localizedDescription.contains("sleep 10 timed out"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("(stopped)"), error.localizedDescription)
        }
        XCTAssertLessThan(DispatchTime.now(), start + 5)
    }

    func testTimeoutVerifiesNestedChildrenHoldingOutput() {
        let command = "/bin/sh -c '/bin/sleep 20 & wait' & wait"
        XCTAssertThrowsError(try SyntheticDiskImage.runOnce(["-c", command], executable: "/bin/sh", timeout: 0.5)) { error in
            XCTAssertTrue(error.localizedDescription.contains("stopped, 2 descendants exited"), error.localizedDescription)
        }
    }

    func testCleanupRecoversFromInspectionAndDetachTimeoutsAndChecksOwnership() throws {
        let image = URL(fileURLWithPath: "/synthetic/test.dmg")
        var devices = ["/dev/disk91", "/dev/disk92", "/dev/disk93"]
        var first = true
        var attempts: [String] = []
        let timeout = NSError(domain: "hdiutil", code: Int(ETIMEDOUT))
        try SyntheticDiskImage.cleanup(image, inspect: {
            if first {
                first = false
                throw timeout
            }
            return devices.map { SyntheticDiskImage.Attachment(device: $0, mounts: []) }
        }, detach: { device in
            attempts.append(device)
            if attempts.count == 1 {
                // disk92 has since been reused by an unrelated image.
                devices.removeAll { $0 == "/dev/disk92" }
                throw timeout
            }
            devices.removeAll { $0 == device }
        })
        XCTAssertEqual(attempts, ["/dev/disk91", "/dev/disk93", "/dev/disk91"])
        XCTAssertTrue(devices.isEmpty)
    }

    func testCleanupReportsTheOriginalInspectionErrorWhenRecoveryFails() {
        let image = URL(fileURLWithPath: "/synthetic/test.dmg")
        var calls = 0
        XCTAssertThrowsError(try SyntheticDiskImage.cleanup(image, listedWithin: 0, inspect: {
            calls += 1
            throw NSError(domain: "hdiutil", code: 1, userInfo: [NSLocalizedDescriptionKey: "inspection \(calls)"])
        }, detach: { _ in XCTFail("No verified device") })) { error in
            XCTAssertTrue(error.localizedDescription.contains("inspection 1"))
            XCTAssertTrue(error.localizedDescription.contains("inspection 4"))
            XCTAssertTrue(error.localizedDescription.contains(image.path))
        }
    }

    func testCleanupWaitsForAListingThatLagsWithoutDetachingAgain() throws {
        let image = URL(fileURLWithPath: "/synthetic/test.dmg")
        let listed = [SyntheticDiskImage.Attachment(device: "/dev/disk91", mounts: [])]
        var inspections = 0
        var detaches = 0
        // Two looks in each of the three passes, then two more that lag.
        try SyntheticDiskImage.cleanup(image, listedWithin: 10, inspect: {
            inspections += 1
            return inspections <= 8 ? listed : []
        }, detach: { _ in
            detaches += 1
            throw NSError(domain: "hdiutil", code: 1, userInfo: [NSLocalizedDescriptionKey: "No such file or directory"])
        })
        XCTAssertEqual(inspections, 9)
        XCTAssertEqual(detaches, 3, "a device is not detached while only its listing is waited for")

        XCTAssertThrowsError(try SyntheticDiskImage.cleanup(image, listedWithin: 0.2, inspect: { listed }, detach: { _ in })) { error in
            let message: String = error.localizedDescription
            XCTAssertTrue(message.contains("Image still attached, 1 records: /dev/disk91 at []"), message)
        }
    }

    func testUnresolvedImageIsNotTreatedAsDetached() {
        let image = URL(fileURLWithPath: "/synthetic/test.dmg")
        let records = SyntheticDiskImage.attachments(image, records: [
            ["image-path": image.path, "system-entities": [["dev-entry": "/dev/disk91s1"]]]
        ])
        XCTAssertThrowsError(try SyntheticDiskImage.cleanup(image, listedWithin: 0, inspect: { records }, detach: { _ in
            XCTFail("Cannot detach a slice")
        })) { error in
            XCTAssertTrue(error.localizedDescription.contains(image.path))
            XCTAssertTrue(error.localizedDescription.contains("No whole device"))
        }
    }

    func testMountMustBelongToTheExactBackingImage() throws {
        let image = URL(fileURLWithPath: "/synthetic/test.dmg")
        let path = "/Volumes/Synthetic"
        let records = SyntheticDiskImage.attachments(image, records: [
            ["image-path": "/other/test.dmg", "system-entities": [
                ["dev-entry": "/dev/disk91", "mount-point": path]
            ]],
            ["image-path": image.path, "system-entities": [
                ["dev-entry": "/dev/disk92"], ["dev-entry": "/dev/disk93s1", "mount-point": path + " 1"]
            ]]
        ])
        XCTAssertThrowsError(try SyntheticDiskImage.mountedDevice(records, at: path, step: "attach")) { error in
            let message: String = error.localizedDescription
            XCTAssertTrue(message.hasPrefix("attach: "), "the step is missing: \(message)")
            XCTAssertTrue(
                message.contains("1 records: /dev/disk92 at [\(path) 1]"),
                "what hdiutil listed is missing: \(message)"
            )
        }
        XCTAssertEqual(try SyntheticDiskImage.mountedDevice(records, at: path + " 1", step: "attach"), "/dev/disk92")
    }

    private func makeImporter() -> FolderImporter {
        FolderImporter(
            geocoder: EjectedDiskSyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {},
            resumeStore: ImportResumeStore(directory: nil)
        )
    }
}

/// A small APFS disk image in a temporary folder, attached at
/// /Volumes/<unique name> without showing in Finder.
///
/// On hosted Macs `hdiutil` now and then fails a create, attach or detach
/// (typically "Resource busy" while the disk image service is still busy
/// with the image before). Each step is tried again a few times, and its own
/// error output is kept so a failure says why. (`-quiet` closes hdiutil's
/// error output too, which is why failures used to say nothing.)
fileprivate final class SyntheticDiskImage {
    let name = "Moments Test \(UUID().uuidString.prefix(8))"
    let image: URL
    var volume: URL { URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true) }
    var isAttached: Bool {
        // Attached again it may get "<name> 1".
        ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []).contains { $0.hasPrefix(name) }
    }

    init(test: XCTestCase) throws {
        image = try Self.makeImageURL(test: test, filename: "synthetic.dmg")
        try Self.run(
            ["create", "-size", "8m", "-fs", "APFS", "-volname", name, "-layout", "GPTSPUD", image.path],
            // A create that failed half way can leave the file behind, and
            // hdiutil won't create over it.
            beforeTryingAgain: {
                try Self.detachRemaining(image)
                if FileManager.default.fileExists(atPath: image.path) {
                    try FileManager.default.removeItem(at: image)
                }
            }
        )
        try attach()
    }

    static func makeImageURL(test: XCTestCase, filename: String) throws -> URL {
        let folder = try SyntheticMediaFixture.makeFolder()
        let image = folder.appendingPathComponent(filename)
        test.addTeardownBlock {
            try Self.detachRemaining(image)
            try FileManager.default.removeItem(at: folder)
        }
        return image
    }

    struct Attachment {
        let device: String?
        let mounts: [String]
    }

    static func attachments(_ image: URL, records: [[String: Any]]) -> [Attachment] {
        let expected = [image.path, image.resolvingSymlinksInPath().path]
        return records.compactMap { record in
            guard let path = record["image-path"] as? String, expected.contains(path) else { return nil }
            let entities = record["system-entities"] as? [[String: Any]] ?? []
            let device = entities.compactMap { $0["dev-entry"] as? String }.first {
                $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil
            }
            // A matching record without a whole device is still an attachment.
            return Attachment(device: device, mounts: entities.compactMap { $0["mount-point"] as? String })
        }
    }

    private static func failure(_ reason: String) -> NSError {
        NSError(domain: "hdiutil", code: Int(EBUSY), userInfo: [NSLocalizedDescriptionKey: reason])
    }

    private static func inspect(_ image: URL, timeout: TimeInterval = 60) throws -> [Attachment] {
        let result = try runOnce(["info", "-plist"], timeout: timeout)
        guard result.status == 0,
              let plist = try PropertyListSerialization.propertyList(from: Data(result.text.utf8), format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            throw failure("Could not inspect disk images (exit \(result.status))")
        }
        return attachments(image, records: images)
    }

    static func detachRemaining(_ image: URL) throws {
        try cleanup(image, inspect: { try inspect(image, timeout: 5) }, detach: { device in
            let result = try runOnce(["detach", "-force", device], timeout: 10)
            if result.status != 0 { throw failure("detach \(device): \(result.text)") }
        })
    }

    // Never unlink before a successful empty inspection. A stalled device must
    // not starve the others, and a disk number may be reused between attempts.
    static func cleanup(
        _ image: URL,
        listedWithin: TimeInterval = SyntheticDiskImage.listedWithin,
        inspect: () throws -> [Attachment],
        detach: (String) throws -> Void
    ) throws {
        var failures: [String] = []
        // Three passes, each with bounded inspection and detach commands.
        for attempt in 1...3 {
            do {
                let records = try inspect()
                if records.isEmpty { return }
                if records.contains(where: { $0.device == nil }) {
                    failures.append("No whole device for matching image")
                }
                for device in Set(records.compactMap(\.device)).sorted() {
                    do {
                        guard try inspect().contains(where: { $0.device == device }) else { continue }
                        try detach(device)
                    } catch {
                        failures.append("\(device): \(error.localizedDescription)")
                    }
                }
            } catch {
                failures.append(error.localizedDescription)
            }
            Thread.sleep(forTimeInterval: 0.1 * Double(attempt))
        }
        // Only looked at from here on, never detached again: a device that is
        // gone may still be listed, and its number may be someone else's soon.
        do {
            try eventually(within: listedWithin) {
                let records = try inspect()
                if !records.isEmpty { throw failure("Image still attached, \(describe(records))") }
            }
            return
        } catch {
            failures.append(error.localizedDescription)
        }
        throw failure("Keeping \(image.path) for recovery. \(failures.joined(separator: " | "))")
    }

    /// `step` and the records go into the error: a failure here once left
    /// nothing to tell an attach from an eject, or what hdiutil had listed.
    static func mountedDevice(_ records: [Attachment], at path: String, step: String) throws -> String {
        guard records.count == 1, let record = records.first, let device = record.device,
              record.mounts.contains(path) else {
            throw failure("\(step): cannot verify the synthetic image owns \(path); \(describe(records))")
        }
        return device
    }

    private static func describe(_ records: [Attachment]) -> String {
        let listed: [String] = records.map { record in
            "\(record.device ?? "no whole device") at [\(record.mounts.joined(separator: ", "))]"
        }
        return "\(records.count) records: \(listed.joined(separator: " | "))"
    }

    /// On a busy Mac `hdiutil info` lags behind what was just attached or
    /// detached (seen once: a device that was gone, still listed). So a check
    /// of the listing is made again until it holds, for this long at most;
    /// what it checks stays the same, and the last failure is thrown.
    static let listedWithin: TimeInterval = 20

    @discardableResult
    static func eventually<Value>(
        within limit: TimeInterval, pause: TimeInterval = 0.5, _ check: () throws -> Value
    ) throws -> Value {
        let deadline = DispatchTime.now() + limit
        while true {
            do {
                return try check()
            } catch {
                guard DispatchTime.now() < deadline else { throw error }
                Thread.sleep(forTimeInterval: pause)
            }
        }
    }

    private func listedDevice(step: String) throws -> String {
        try Self.eventually(within: Self.listedWithin) {
            try Self.mountedDevice(Self.inspect(image), at: volume.path, step: step)
        }
    }

    func attach() throws {
        let path = volume.path
        try Self.run(
            ["attach", "-nobrowse", "-noautoopen", "-noverify", image.path],
            until: { FileManager.default.fileExists(atPath: path) }
        )
        _ = try listedDevice(step: "attach")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the disk image is not at \(path)")
    }

    func eject() throws {
        let device = try listedDevice(step: "before eject")
        try Self.run(["detach", device], until: {
            // The disk of a detach that reported an error can be gone and
            // still be listed for a moment.
            let gone: Bool? = try? Self.eventually(within: 5) {
                guard try Self.inspect(image).isEmpty else { throw Self.failure("still listed") }
                return true
            }
            return gone == true
        }, validate: {
            guard try listedDevice(step: "before detach") == device else {
                throw Self.failure("Synthetic device changed before eject")
            }
        })
        XCTAssertFalse(isAttached)
    }

    /// Runs hdiutil, trying again after a short wait when it fails.
    /// `until` says whether a failed run did what it should anyway (a detach
    /// that reports an error after the volume is gone); then it isn't run
    /// again. Every failed run's exit code and output end up in the error.
    @discardableResult
    static func run(
        _ arguments: [String],
        attempts: Int = 5,
        pause: TimeInterval = 1,
        until done: () throws -> Bool = { false },
        validate: () throws -> Void = {},
        beforeTryingAgain: () throws -> Void = {}
    ) throws -> String {
        var failures: [String] = []
        for attempt in 1...attempts {
            try validate()
            let result: (status: Int32, text: String) = try runOnce(arguments)
            if result.status == 0 { return result.text }
            let output: String = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let failure = "attempt \(attempt): exit \(result.status): \(output)"
            failures.append(failure)
            print("hdiutil \(arguments.first ?? "") failed, \(failure)")
            if try done() { return result.text }
            guard attempt < attempts else { break }
            try beforeTryingAgain()
            Thread.sleep(forTimeInterval: pause * Double(attempt))
        }
        let command: String = arguments.joined(separator: " ")
        let reasons: String = failures.joined(separator: " | ")
        throw NSError(domain: "hdiutil", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "hdiutil \(command) failed \(failures.count) times: \(reasons)"
        ])
    }

    // DiskImages helpers and formatters can each have their own process
    // group. Follow parent links for every command, never names or groups.
    private struct Child {
        let pid: pid_t
        let parent: pid_t
        let seconds: UInt64
        let microseconds: UInt64

        static func read(_ pid: pid_t) throws -> Child? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            guard bytes == size else {
                let code = errno
                if kill(pid, 0) == -1 && errno == ESRCH { return nil }
                throw SyntheticDiskImage.failure("Cannot identify PID \(pid), errno \(code)")
            }
            return Child(pid: pid, parent: pid_t(info.pbi_ppid),
                         seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        }

        func current() throws -> Child? {
            guard let now = try Self.read(pid), seconds == now.seconds,
                  microseconds == now.microseconds else { return nil }
            return now
        }
    }

    private static func childPIDs(_ pid: pid_t) throws -> [pid_t] {
        var capacity = 16
        while capacity <= 4096 {
            var children = [pid_t](repeating: 0, count: capacity)
            errno = 0
            let count = children.withUnsafeMutableBytes { buffer in
                proc_listchildpids(pid, buffer.baseAddress, Int32(buffer.count))
            }
            guard count >= 0, count != 0 || errno == 0 else {
                throw failure("Cannot enumerate children of PID \(pid), errno \(errno)")
            }
            if Int(count) < capacity { return Array(children.prefix(Int(count))) }
            capacity *= 2
        }
        throw failure("Incomplete child list for PID \(pid)")
    }

    private static func stopTree(_ process: Process, exited: DispatchSemaphore) -> String {
        let deadline = DispatchTime.now() + 2
        var issues: [String] = []
        var tracked: [Child] = []
        func stopChildren(_ parent: pid_t) {
            do {
                for pid in try childPIDs(parent) where pid > 1 {
                    do {
                        guard let child = try Child.read(pid) else { continue }
                        guard child.parent == parent else {
                            issues.append("PID \(pid) changed parent during enumeration")
                            continue
                        }
                        tracked.append(child)
                        stopChildren(pid)
                        guard let current = try child.current() else { continue }
                        guard current.parent == parent else {
                            issues.append("PID \(pid) no longer belongs to PID \(parent)")
                            continue
                        }
                        if kill(pid, SIGKILL) != 0 && errno != ESRCH {
                            issues.append("Cannot kill PID \(pid), errno \(errno)")
                        }
                    } catch { issues.append(error.localizedDescription) }
                }
            } catch { issues.append(error.localizedDescription) }
        }

        if process.isRunning { stopChildren(process.processIdentifier) }
        if process.isRunning && kill(process.processIdentifier, SIGKILL) != 0 && errno != ESRCH {
            issues.append("Cannot kill command PID \(process.processIdentifier), errno \(errno)")
        }
        if exited.wait(timeout: deadline) != .success { issues.append("Command did not exit") }
        var pending = tracked
        // A dying process can disappear from proc_pidinfo while kill(pid, 0)
        // still sees it until it is reaped. Keep checking that same identity
        // through the grace period. Never signal again during verification.
        var uncertain: [pid_t: String] = [:]
        repeat {
            pending = pending.filter { child in
                do {
                    let current = try child.current()
                    uncertain[child.pid] = nil
                    return current != nil
                } catch {
                    uncertain[child.pid] = error.localizedDescription
                    return true
                }
            }
            if pending.isEmpty || DispatchTime.now() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.02)
        } while true
        for child in pending {
            issues.append(uncertain[child.pid] ?? "Surviving PID \(child.pid)")
        }
        if !issues.isEmpty { return issues.joined(separator: " | ") }
        return tracked.isEmpty ? "stopped" : "stopped, \(tracked.count) descendants exited"
    }

    static func runOnce(
        _ arguments: [String],
        executable: String = "/usr/bin/hdiutil",
        timeout: TimeInterval = 60
    ) throws -> (status: Int32, text: String) {
        // A helper can inherit the output descriptor and outlive hdiutil.
        // An unlinked regular file needs neither pipe draining nor an EOF wait.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url, options: .withoutOverwriting)
        let output: FileHandle
        do {
            output = try FileHandle(forUpdating: url)
            try FileManager.default.removeItem(at: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = arguments.first == "info" ? FileHandle.nullDevice : output
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            let outcome = stopTree(process, exited: exited)
            let command = ([URL(fileURLWithPath: executable).lastPathComponent] + arguments).joined(separator: " ")
            let reason = "\(command) timed out after \(timeout)s (\(outcome))"
            if executable == "/usr/bin/hdiutil" { print(reason) }
            throw NSError(domain: "hdiutil", code: Int(ETIMEDOUT), userInfo: [NSLocalizedDescriptionKey: reason])
        }
        try output.seek(toOffset: 0)
        let data = try output.readToEnd() ?? Data()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

private struct EjectedDiskSyntheticGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: MomentsCore.GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
