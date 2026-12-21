import Foundation
import SwiftData
import XCTest
import MomentsCore
@testable import Moments

/// Folders picked while one imports (review item 2): they wait their turn
/// instead of stopping it; Cancel stops only the running one, and Resume
/// goes on with that one, reading only what it had not read; a folder that
/// fails leaves the others to finish; the summary goes by itself, but not
/// from under the pointer. Synthetic photos in temporary folders only.
@MainActor
final class FolderImportLineTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_767_225_600)

    func testAFolderPickedDuringAnImportWaitsItsTurnAndBothComeIn() async throws {
        let slow: URL = try makeFolder(named: "synthetic-slow", photos: 3, firstMarker: 1)
        let quick: URL = try makeFolder(named: "synthetic-quick", photos: 2, firstMarker: 11)
        let gate = ReadGate(holding: "synthetic-slow")
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: gate)

        controller.start(folder: slow)
        try await waitUntilReading(controller)
        controller.start(folder: quick)

        XCTAssertEqual(controller.line.running?.name, "synthetic-slow", "the second folder stopped the first")
        XCTAssertEqual(controller.line.waiting.map(\.name), ["synthetic-quick"])
        await gate.open()
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(controller.state, .finished)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 5)
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-slow", "synthetic-quick"])
        XCTAssertEqual(controller.line.imported.map(\.count), [3, 2])
        XCTAssertEqual(controller.line.stopped, [])
        XCTAssertTrue(controller.showsSummary)
        XCTAssertEqual(controller.progress.completed, 5)
        XCTAssertEqual(Set(controller.importedItemIDs).count, 5)
        let ids: Set<String> = Set(try container.mainContext.fetch(FetchDescriptor<MediaItem>()).map(\.id))
        XCTAssertEqual(Set(controller.importedItemIDs), ids, "View shows other photos than the ones that came in")
    }

    func testCancelStopsOnlyTheRunningFolderAndResumeGoesOnWithIt() async throws {
        let slow: URL = try makeFolder(named: "synthetic-slow", photos: 3, firstMarker: 21)
        let quick: URL = try makeFolder(named: "synthetic-quick", photos: 2, firstMarker: 31)
        let gate = ReadGate(holding: "synthetic-slow")
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: gate)

        controller.start(folder: slow)
        try await waitUntilReading(controller)
        controller.start(folder: quick)
        controller.cancel()
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        // The waiting folder went on; the stopped one says how far it read.
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 2)
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-quick"])
        XCTAssertEqual(controller.line.stopped.count, 1)
        let stopped: ImportController.Line.Stopped = try XCTUnwrap(controller.line.stopped.first)
        XCTAssertEqual(stopped.entry.name, "synthetic-slow")
        XCTAssertEqual(stopped.total, 3)
        XCTAssertGreaterThanOrEqual(stopped.read ?? 0, 1)
        XCTAssertTrue(controller.canRetry)

        await gate.open()
        controller.resume(stopped)
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 5)
        XCTAssertEqual(controller.line.stopped, [])
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-slow"], "Resume ran another folder")
        // What the stopped import had read is not read again.
        let firstRead: String? = await gate.firstHeldFolderRead
        let reads: [String: Int] = await gate.reads
        let first: String = try XCTUnwrap(firstRead)
        XCTAssertEqual(reads[first], 1, "Resume read \(first) again")
    }

    func testAFolderThatFailsLeavesTheOthersToFinishAndTryAgainRunsOnlyIt() async throws {
        let empty: URL = try makeFolder(named: "synthetic-empty", photos: 0, firstMarker: 0)
        let good: URL = try makeFolder(named: "synthetic-good", photos: 2, firstMarker: 41)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: nil)

        controller.start([.folder(empty), .folder(good)])
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 2)
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-good"])
        XCTAssertEqual(controller.line.failed.count, 1)
        let failed: ImportController.Line.Failed = try XCTUnwrap(controller.line.failed.first)
        XCTAssertEqual(failed.entry?.name, "synthetic-empty")
        XCTAssertEqual(failed.reason, FolderImportError.noSupportedMedia.localizedDescription)

        try SyntheticMediaFixture.writeJPEG(at: empty.appendingPathComponent("synthetic-late.jpg"), date: date, marker: 51)
        controller.retry(failed)
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 3)
        XCTAssertEqual(controller.line.failed, [])
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-empty"], "Try Again ran another folder")
    }

    func testTheSummaryGoesByItselfButNotFromUnderThePointer() async throws {
        let folder: URL = try makeFolder(named: "synthetic-summary", photos: 1, firstMarker: 61)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: nil, summaryShownFor: .milliseconds(500))

        controller.start(folder: folder)
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }
        XCTAssertTrue(controller.showsSummary)
        controller.summaryIsHovered = true
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(controller.showsSummary, "the summary went from under the pointer")

        controller.summaryIsHovered = false
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.showsSummary }
        XCTAssertEqual(controller.line.imported, [])
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 1, "closing the summary took photos away")
    }

    func testCancelRightAfterPickingStopsThatFolder() async throws {
        let folder: URL = try makeFolder(named: "synthetic-early", photos: 2, firstMarker: 71)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: nil)

        // Before the import's own task has started.
        controller.start(folder: folder)
        controller.cancel()
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(controller.line.stopped.map(\.entry.name), ["synthetic-early"])
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 0)
        XCTAssertEqual(controller.finishedImportCount, 0, "a line with only a stopped import counts as finished")
        XCTAssertEqual(controller.state, .cancelled)
    }

    func testAFolderDroppedDuringAnImportWaitsItsTurn() async throws {
        let slow: URL = try makeFolder(named: "synthetic-slow", photos: 3, firstMarker: 81)
        let dropped: URL = try makeFolder(named: "synthetic-dropped", photos: 1, firstMarker: 91)
        let gate = ReadGate(holding: "synthetic-slow")
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: gate)

        controller.start(folder: slow)
        try await waitUntilReading(controller)
        controller.importDropped([dropped])
        // The same folder asked for again while it runs is one import.
        controller.start(folder: slow)

        XCTAssertEqual(controller.line.running?.name, "synthetic-slow")
        XCTAssertEqual(controller.line.waiting.map(\.name), ["synthetic-dropped"])
        await gate.open()
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 4)
        XCTAssertEqual(controller.finishedImportCount, 1, "one line, counted once")
    }

    func testANewPickWhileTheSummaryShowsStartsAFreshLine() async throws {
        let first: URL = try makeFolder(named: "synthetic-first", photos: 1, firstMarker: 101)
        let second: URL = try makeFolder(named: "synthetic-second", photos: 1, firstMarker: 111)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: nil)
        controller.start(folder: first)
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }
        XCTAssertTrue(controller.showsSummary)
        controller.summaryIsHovered = true

        controller.start(folder: second)

        XCTAssertFalse(controller.showsSummary)
        XCTAssertFalse(controller.summaryIsHovered, "a summary taken from under the pointer keeps it as hovered")
        XCTAssertEqual(controller.line.imported, [])
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-second"], "the summary counts the last line only")
        XCTAssertEqual(controller.finishedImportCount, 2)
    }

    func testAFailureCountsAsAnImportThatEnded() async throws {
        let empty: URL = try makeFolder(named: "synthetic-nothing", photos: 0, firstMarker: 0)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container, gate: nil)

        controller.start(folder: empty)
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(controller.finishedImportCount, 1)
        XCTAssertFalse(controller.showsSummary, "no summary without an import that came in")
        guard case .failed = controller.state else { return XCTFail("Expected a failure, got \(controller.state)") }
    }

    // MARK: - Helpers

    /// A folder of `photos` synthetic JPEGs, named after the folder.
    private func makeFolder(named name: String, photos: Int, firstMarker: Int) throws -> URL {
        let parent: URL = try SyntheticMediaFixture.makeFolder()
        addTeardownBlock { SyntheticMediaFixture.removeFolder(parent) }
        let folder: URL = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<photos {
            let marker: Int = firstMarker + index
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appendingPathComponent("\(name)-\(index + 1).jpg"),
                date: date.addingTimeInterval(Double(marker) * 60),
                marker: marker
            )
        }
        return folder
    }

    private func makeController(
        _ container: ModelContainer,
        gate: ReadGate?,
        summaryShownFor: Duration = .seconds(10)
    ) throws -> ImportController {
        let name: String = "Moments-FolderImportLineTests-\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults(name))
        // One store for every import, as in the app: a resumed import finds
        // what the stopped one read.
        let resumeStore = ImportResumeStore(directory: nil)
        let controller = ImportController(
            userDefaults: defaults,
            summaryShownFor: summaryShownFor,
            makeImporter: { () -> FolderImporter in
                FolderImporter(
                    geocoder: LineSyntheticGeocoder(),
                    geocodeCache: ImportGeocodeCache(),
                    geocodeDelay: { true },
                    timeZoneDelay: {},
                    resumeStore: resumeStore,
                    readMetadata: { (url: URL) async throws -> ImportedMediaMetadata in
                        try await gate?.pass(url)
                        return try await MediaMetadataReader().read(url: url)
                    }
                )
            }
        )
        controller.configure(container: container, startsBackgroundWork: false)
        return controller
    }

    /// The held folder's first file is read; the rest wait at the gate.
    private func waitUntilReading(_ controller: ImportController) async throws {
        try await wait(controller) { (controller: ImportController) -> Bool in
            controller.progress.phase == .readingMetadata && controller.progress.completed >= 1
        }
    }

    private func wait(_ controller: ImportController, _ predicate: @escaping (ImportController) -> Bool) async throws {
        for _ in 0..<1_000 {
            if predicate(controller) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the folder imports, state \(controller.state)")
    }
}

/// Lets the first read of one folder's files through and holds the rest
/// until opened, so a test can act while that folder is being read. Counts
/// every read, by file name.
private actor ReadGate {
    private let folderName: String
    private var isOpen = false
    private(set) var reads: [String: Int] = [:]
    /// The file of the held folder that went through before the gate opened.
    private(set) var firstHeldFolderRead: String?

    init(holding folderName: String) {
        self.folderName = folderName
    }

    func open() {
        isOpen = true
    }

    func pass(_ url: URL) async throws {
        let name: String = url.lastPathComponent
        reads[name, default: 0] += 1
        guard url.deletingLastPathComponent().lastPathComponent == folderName else { return }
        if firstHeldFolderRead == nil {
            firstHeldFolderRead = name
            return
        }
        while !isOpen {
            // Throws once the import is cancelled.
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

private struct LineSyntheticGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: MomentsCore.GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
