import Foundation
import QuartzCore
import SwiftData
import XCTest
@testable import Moments

/// How long the "before update" backup holds a launch, on a synthetic
/// library of the size asked for. At launch it runs on the main thread
/// before the window shows, so this time is how long the launch waits.
///
/// Only when asked: `MOMENTS_BACKUP_TIMING_COUNT=<photos>` (xcodebuild passes
/// `TEST_RUNNER_MOMENTS_BACKUP_TIMING_COUNT` through), as the manual macOS
/// run's `backup_timing_count` does. Everything is generated and lives in a
/// temporary folder; the user's store is never touched.
@MainActor
final class UpgradeBackupTimingTests: XCTestCase {
    func testUpgradeBackupTimeOnASyntheticLibrary() async throws {
        let environment: [String: String] = ProcessInfo.processInfo.environment
        guard let count = Int(environment["MOMENTS_BACKUP_TIMING_COUNT"] ?? ""), count > 0 else {
            throw XCTSkip("Set MOMENTS_BACKUP_TIMING_COUNT to time the upgrade backup")
        }
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "moments-backup-timing-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let location = LibraryLocation(storeURL: folder.appending(path: "Moments.store"), correctionLogURL: folder.appending(path: "trip-corrections.jsonl"))
        let suiteName: String = "moments-backup-timing-\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults(suiteName))

        // The library as the page probe makes it: the real import with a
        // synthetic source, then faces, notes and chapters.
        let built: String = try await Self.makeLibrary(count: count, at: location.storeURL)
        let megabytes: Double = Double(LibraryBackup.librarySize(location)) / 1_048_576

        // At launch the store is not open yet and its log is folded in. Here
        // the container may still be open until the run loop turns, with a
        // large write-ahead log, which the copy then also reads: the time is
        // at most what a launch waits.
        var lines: [String] = ["library: \(built), \(String(format: "%.0f", megabytes)) MB"]
        for run in 1...2 {
            let started: CFTimeInterval = CACurrentMediaTime()
            let backup: URL = try LibraryBackup.makeBackup(.beforeUpgrade, location: location, defaults: defaults)
            let seconds: Double = CACurrentMediaTime() - started
            lines.append(String(format: "run %d: %.2f s", run, seconds))
            try FileManager.default.removeItem(at: backup)
        }
        let report: String = "UPGRADE-BACKUP-TIMING (\(count) photos)\n" + lines.joined(separator: "\n")
        print(report)
        let attachment = XCTAttachment(string: report)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Builds the synthetic library in an on-disk store and closes it again.
    private static func makeLibrary(count: Int, at storeURL: URL) async throws -> String {
        let container: ModelContainer = try MomentsPersistence.makeContainer(url: storeURL)
        typealias Shape = (assets: [PhotosAssetDescriptor], lookalikes: [String: String])
        let shape: Shape = await Task.detached { () -> Shape in
            SyntheticLibraryShape(count: count).make()
        }.value
        let importer = PhotosImporter(
            source: SyntheticPhotosSource(assets: shape.assets, lookalikes: shape.lookalikes),
            geocoder: SyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(fileURL: nil)
        )
        let summary: ImportSummary = try await importer.importPhotos(selection: .all, container: container)
        // Off the main actor, as the app runs it.
        let traces: String = try await Task.detached(priority: .utility) { () throws -> String in
            try StressLibrary.addUseTraces(container: container)
        }.value
        return "imported \(summary.importedCount), \(traces)"
    }
}
