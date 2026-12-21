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
            try? FileManager.default.removeItem(at: image)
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
        XCTAssertFalse(try Self.attachedDevices(image).isEmpty, "Teardown cannot identify the attached image")
    }

    static func makeImageURL(test: XCTestCase, filename: String) throws -> URL {
        let folder = try SyntheticMediaFixture.makeFolder()
        let image = folder.appendingPathComponent(filename)
        test.addTeardownBlock {
            defer {
                do { try FileManager.default.removeItem(at: folder) }
                catch { XCTFail("Could not remove synthetic disk folder: \(error)") }
            }
            try Self.detachRemaining(image)
        }
        return image
    }

    // An interrupted create can leave a whole disk without a mounted volume.
    // Only take device nodes from the record for this fixture's backing file.
    private static func attachedDevices(_ image: URL) throws -> [String] {
        let result = try runOnce(["info", "-plist"])
        guard result.status == 0,
              let plist = try PropertyListSerialization.propertyList(from: Data(result.text.utf8), format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            throw NSError(domain: "hdiutil", code: Int(result.status), userInfo: [
                NSLocalizedDescriptionKey: "Could not inspect attached disk images (exit \(result.status))"
            ])
        }
        let expected = [image.path, image.resolvingSymlinksInPath().path]
        return images.compactMap { entry in
            guard let path = entry["image-path"] as? String,
                  expected.contains(path),
                  let entities = entry["system-entities"] as? [[String: Any]] else { return nil }
            return entities.compactMap { $0["dev-entry"] as? String }.first {
                $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil
            }
        }
    }

    private static func detachRemaining(_ image: URL) throws {
        for attempt in 1...3 {
            let devices = try attachedDevices(image)
            if devices.isEmpty { return }
            for device in devices {
                let result = try runOnce(["detach", "-force", device])
                if result.status != 0 { print("hdiutil detach \(device): \(result.text)") }
            }
            Thread.sleep(forTimeInterval: 0.1 * Double(attempt))
        }
        guard try attachedDevices(image).isEmpty else {
            throw NSError(domain: "hdiutil", code: Int(EBUSY), userInfo: [
                NSLocalizedDescriptionKey: "Could not detach \(image.lastPathComponent) after three attempts"
            ])
        }
    }

    func attach() throws {
        let path = volume.path
        try Self.run(
            ["attach", "-nobrowse", "-noautoopen", "-noverify", image.path],
            until: { FileManager.default.fileExists(atPath: path) }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the disk image is not at \(path)")
    }

    func eject() throws {
        let path = volume.path
        try Self.run(["detach", path], until: { !FileManager.default.fileExists(atPath: path) })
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
        until done: () -> Bool = { false },
        beforeTryingAgain: () throws -> Void = {}
    ) throws -> String {
        var failures: [String] = []
        for attempt in 1...attempts {
            let result: (status: Int32, text: String) = try runOnce(arguments)
            if result.status == 0 { return result.text }
            let output: String = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let failure = "attempt \(attempt): exit \(result.status): \(output)"
            failures.append(failure)
            print("hdiutil \(arguments.first ?? "") failed, \(failure)")
            if done() { return result.text }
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

    // During create, diskimages-helper can spawn another helper and newfs_apfs
    // in separate process groups. Killing only hdiutil leaves the formatter
    // holding the deleted image. Follow only this create's own child tree.
    private static func stopCreateChildren(of parent: pid_t) {
        var children = [pid_t](repeating: 0, count: 16)
        let count = children.withUnsafeMutableBytes { buffer in
            proc_listchildpids(parent, buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { return }
        for child in children where child > 1 {
            var path = [CChar](repeating: 0, count: 4096)
            let length = path.withUnsafeMutableBytes { buffer in
                proc_pidpath(child, buffer.baseAddress, UInt32(buffer.count))
            }
            guard length > 0 else { continue }
            let executable = String(cString: path)
            if executable.hasSuffix("/diskimages-helper") {
                stopCreateChildren(of: child)
            } else if !executable.hasSuffix("/newfs_apfs") && !executable.hasSuffix("/newfs_hfs") {
                continue
            }
            kill(child, SIGKILL)
        }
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
            if process.isRunning && arguments.first == "create" {
                stopCreateChildren(of: process.processIdentifier)
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            let stopped = exited.wait(timeout: .now() + 2) == .success
            let command = ([URL(fileURLWithPath: executable).lastPathComponent] + arguments).joined(separator: " ")
            let reason = "\(command) timed out after \(timeout)s (\(stopped ? "stopped" : "still running after SIGKILL"))"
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
