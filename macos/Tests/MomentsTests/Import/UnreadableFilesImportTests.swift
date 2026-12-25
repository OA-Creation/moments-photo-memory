import Foundation
import SwiftData
import XCTest
import MomentsCore
@testable import Moments

/// Files Moments can't read and folders of only screenshots (review item 3):
/// a file with no size or nothing to decode is not imported but counted and
/// named; a folder that holds nothing else ends without a failure, with a
/// line of its own saying why; one folder like that doesn't stop the others.
/// Synthetic files in temporary folders only.
@MainActor
final class UnreadableFilesImportTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_767_225_600)

    func testAFileThatIsNotAPictureIsNotReadAsAPhoto() async throws {
        let folder: URL = try makeFolder(named: "synthetic-junk", photos: 0, unreadable: 0)
        let random: URL = folder.appendingPathComponent("IMG_8001.jpg")
        try randomBytes(30_000).write(to: random)
        let empty: URL = folder.appendingPathComponent("IMG_8002.jpg")
        try Data().write(to: empty)
        let video: URL = folder.appendingPathComponent("IMG_8003.mov")
        try randomBytes(30_000).write(to: video)

        for url in [random, empty, video] {
            do {
                _ = try await MediaMetadataReader().read(url: url)
                XCTFail("\(url.lastPathComponent) was read as a photo or video")
            } catch MediaMetadataReaderError.unreadable {
            }
        }
    }

    func testFilesThatCantBeReadAreLeftOutAndNamed() async throws {
        let folder: URL = try makeFolder(named: "synthetic-mixed", photos: 3, unreadable: 2)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)

        let summary: ImportSummary = try await Self.makeImporter().importFolder(folder, container: container)

        XCTAssertEqual(summary.importedCount, 3)
        XCTAssertEqual(summary.unreadableFiles.map(\.lastPathComponent), ["IMG_9001.jpg", "IMG_9002.jpg"])
        let names: Set<String> = Set(try container.mainContext.fetch(FetchDescriptor<MediaItem>()).compactMap(\.originalFileName))
        XCTAssertEqual(names, ["synthetic-mixed-1.jpg", "synthetic-mixed-2.jpg", "synthetic-mixed-3.jpg"])
    }

    /// A picture of somebody else's photo of the same file lies here: the new
    /// photo gets one of its own before it is in the library.
    func testAnImportReplacesAPictureOfTheSameFile() async throws {
        let folder: URL = try makeFolder(named: "synthetic-same", photos: 1, unreadable: 0)
        let first: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let id: String = try await Self.makeImporter().importFolder(folder, container: first).importedItemIDs[0]
        let previews = SharedPreviewFiles(folder: folder.deletingLastPathComponent().appendingPathComponent("previews-\(UUID().uuidString)"))
        addTeardownBlock { try? FileManager.default.removeItem(at: previews.folder) }
        let theirs = Data("somebody else's".utf8)
        _ = try previews.write(theirs, mediaID: id)

        var importer: FolderImporter = Self.makeImporter()
        importer.previews = previews
        let second: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        _ = try await importer.importFolder(folder, container: second)
        XCTAssertNotNil(previews.data(mediaID: id))
        XCTAssertNotEqual(previews.data(mediaID: id), theirs)
    }

    func testAFolderOfOnlyUnreadableFilesBringsNothingIn() async throws {
        let folder: URL = try makeFolder(named: "synthetic-junk", photos: 0, unreadable: 5)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)

        // Not a failure: trying again would read the same files.
        let summary: ImportSummary = try await Self.makeImporter().importFolder(folder, container: container)

        XCTAssertEqual(summary.importedCount, 0)
        XCTAssertEqual(summary.unreadableFiles.count, 5)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 0)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Trip>()), 0, "no chapter named after the folder")
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<ImportSource>()), 0)
    }

    func testTheStatusLineSaysWhatEachFolderLeftOutAndNoneStopsTheOthers() async throws {
        let shots: URL = try makeFolder(named: "synthetic-shots", photos: 0, unreadable: 0)
        for index in 1...2 {
            try SyntheticMediaFixture.writeJPEG(at: shots.appendingPathComponent("Screenshot 2026-01-0\(index) at 10.00.00.png"), date: date, marker: 70 + index)
        }
        let junk: URL = try makeFolder(named: "synthetic-junk", photos: 0, unreadable: 5)
        let mixed: URL = try makeFolder(named: "synthetic-mixed", photos: 3, unreadable: 2)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container)

        controller.start([.folder(shots), .folder(junk), .folder(mixed)])
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 3)
        XCTAssertEqual(controller.state, .finished)
        XCTAssertEqual(controller.finishedImportCount, 1)
        XCTAssertEqual(controller.line.failed, [], "nothing to try again")
        XCTAssertEqual(controller.line.leftOut.map(\.entry.name), ["synthetic-shots", "synthetic-junk"])
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-mixed"])
        XCTAssertEqual(controller.line.unreadableFiles.count, 2)
        XCTAssertTrue(controller.showsSummary)
        XCTAssertTrue(FolderImportStatusRows.hasContent(controller))

        let shotsLine: ImportController.Line.LeftOut = try XCTUnwrap(controller.line.leftOut.first)
        XCTAssertEqual(shotsLine.screenshots, 2)
        XCTAssertEqual(
            FolderImportStatusRows.leftOutText(shotsLine),
            localizedFixture(
                english: "“synthetic-shots” has only 2 screenshots, so nothing was imported.",
                german: "„synthetic-shots“ enthält nur 2 Bildschirmfotos, daher wurde nichts importiert.",
                simplifiedChinese: "「synthetic-shots」里只有 2 张截图，没有导入。"
            )
        )
        let junkLine: ImportController.Line.LeftOut = controller.line.leftOut[1]
        XCTAssertEqual(junkLine.unreadable.count, 5)
        XCTAssertEqual(
            FolderImportStatusRows.leftOutText(junkLine),
            localizedFixture(
                english: "None of the 5 files in “synthetic-junk” can be read (they aren't photos, or they're damaged), so nothing was imported.",
                german: "Keine der 5 Dateien in „synthetic-junk“ lässt sich lesen (sie sind keine Fotos oder beschädigt), daher wurde nichts importiert.",
                simplifiedChinese: "「synthetic-junk」里的 5 个文件都读不了（不是照片，或者已经损坏），没有导入。"
            )
        )

        // Said beside the summary of the import that left them out.
        XCTAssertTrue(FolderImportStatusRows.unreadableIsTheSummarys(controller.line))
        // The summary goes by itself; the files that couldn't be read stay
        // on a line of their own until closed.
        controller.dismissSummary()
        XCTAssertFalse(FolderImportStatusRows.unreadableIsTheSummarys(controller.line))
        XCTAssertEqual(controller.line.unreadableFiles.count, 2)
        XCTAssertTrue(FolderImportStatusRows.hasContent(controller))
        controller.dismissUnreadable()
        // "Also Import" on the screenshots' line brings just those two in,
        // as ordinary photos, and the line goes.
        XCTAssertEqual(shotsLine.screenshotFiles.count, 2)
        controller.importScreenshots(shotsLine)
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning && controller.finishedImportCount == 2 }
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 5)
        XCTAssertEqual(controller.line.leftOut.map(\.entry.name), ["synthetic-junk"])
        let shown: Int = try container.mainContext.fetchCount(FetchDescriptor<MediaItem>(predicate: #Predicate<MediaItem> { $0.isScreenshot == false }))
        XCTAssertEqual(shown, 5, "screenshots asked for show like any photo")
        controller.dismissSummary()
        controller.dismiss(junkLine)
        XCTAssertFalse(FolderImportStatusRows.hasContent(controller))
    }

    /// Files an earlier import couldn't read are not said beside the next
    /// import's summary, which keeps its View; closing their line leaves
    /// that summary.
    func testFilesAnEarlierImportCouldntReadStandApartFromTheNextSummary() async throws {
        let mixed: URL = try makeFolder(named: "synthetic-mixed", photos: 3, unreadable: 2)
        let clean: URL = try makeFolder(named: "synthetic-clean", photos: 2, unreadable: 0)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let controller: ImportController = try makeController(container)

        controller.start([.folder(mixed)])
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }
        XCTAssertTrue(FolderImportStatusRows.unreadableIsTheSummarys(controller.line))

        controller.start([.folder(clean)])
        try await wait(controller) { (controller: ImportController) -> Bool in !controller.isRunning }
        XCTAssertEqual(controller.line.imported.map(\.entry.name), ["synthetic-clean"])
        XCTAssertEqual(controller.line.unreadableFiles.count, 2, "the earlier import's files stay until closed")
        XCTAssertFalse(FolderImportStatusRows.unreadableIsTheSummarys(controller.line))
        XCTAssertTrue(controller.showsSummary)

        controller.dismissUnreadable()
        XCTAssertTrue(controller.showsSummary, "closing the files' line closed the next import's summary")
        XCTAssertEqual(controller.line.unreadableFiles, [])
    }

    /// Only files that are still there count as ones Moments can't read,
    /// whatever the error: one taken away meanwhile is only left out.
    func testOnlyFilesStillThereCountAsUnreadable() async throws {
        let folder: URL = try makeFolder(named: "synthetic-io", photos: 3, unreadable: 0)
        let failing: String = "synthetic-io-1.jpg"
        let taken: String = "synthetic-io-2.jpg"
        let importer: FolderImporter = Self.makeImporter(readMetadata: { (url: URL) async throws -> ImportedMediaMetadata in
            if url.lastPathComponent == failing { throw CocoaError(.fileReadUnknown) }
            if url.lastPathComponent == taken {
                try FileManager.default.removeItem(at: url)
                throw CocoaError(.fileReadNoSuchFile)
            }
            return try await MediaMetadataReader().read(url: url)
        })
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)

        let summary: ImportSummary = try await importer.importFolder(folder, container: container)

        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.unreadableFiles.map(\.lastPathComponent), [failing])
    }

    /// A folder that goes away while it is read (its disk ejected, or moved)
    /// is not a folder of damaged files: the import fails with Try Again,
    /// keeping what it read, and goes on from there once the folder is back.
    func testAFolderThatGoesAwayMidImportFailsAndGoesOnWhenBack() async throws {
        let folder: URL = try makeFolder(named: "synthetic-away", photos: 5, unreadable: 0)
        let away: URL = folder.deletingLastPathComponent().appendingPathComponent("synthetic-away-moved", isDirectory: true)
        let store = ImportResumeStore(directory: nil)
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let reads = ReadCounter()
        let first: FolderImporter = Self.makeImporter(resumeStore: store, readMetadata: { (url: URL) async throws -> ImportedMediaMetadata in
            if await reads.next() == 3 {
                try FileManager.default.moveItem(at: folder, to: away)
                throw MediaMetadataReaderError.unreadable(url)
            }
            return try await MediaMetadataReader().read(url: url)
        })

        do {
            _ = try await first.importFolder(folder, container: container)
            XCTFail("A folder that went away was imported")
        } catch FolderImportError.folderGone(let name, let diskNotConnected) {
            XCTAssertEqual(name, "synthetic-away")
            XCTAssertFalse(diskNotConnected, "a temporary folder is on the startup disk")
        }
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MediaItem>()), 0, "nothing of it is in yet")
        XCTAssertEqual(
            FolderImportError.folderGone(name: "synthetic-away", diskNotConnected: false).localizedDescription,
            localizedFixture(
                english: "The folder is no longer where it was",
                german: "Der Ordner ist nicht mehr da, wo er war",
                simplifiedChinese: "文件夹不在原来的位置了"
            )
        )
        XCTAssertEqual(
            FolderImportError.folderGone(name: "synthetic-away", diskNotConnected: true).localizedDescription,
            localizedFixture(
                english: "Disk not connected",
                german: "Datenträger nicht verbunden",
                simplifiedChinese: "磁盘未连接"
            )
        )

        // Tried again while it is still away: the same reason, not a file
        // that could not be opened.
        do {
            _ = try await first.importFolder(folder, container: container)
            XCTFail("A folder that is away was imported")
        } catch FolderImportError.folderGone {
        }

        try FileManager.default.moveItem(at: away, to: folder)
        let again = ReadCounter()
        let second: FolderImporter = Self.makeImporter(resumeStore: store, readMetadata: { (url: URL) async throws -> ImportedMediaMetadata in
            _ = await again.next()
            return try await MediaMetadataReader().read(url: url)
        })
        let summary: ImportSummary = try await second.importFolder(folder, container: container)
        XCTAssertEqual(summary.importedCount, 5)
        XCTAssertEqual(summary.unreadableFiles, [])
        let reread: Int = await again.count
        XCTAssertEqual(reread, 3, "only the three it had not read are read; the two read before it went away are kept")
    }

    func testTheSummarySaysTheScreenshotsItSkipped() {
        var line = ImportController.Line()
        _ = line.add([(job: .folder(URL(fileURLWithPath: "/synthetic/a")), name: "a")])
        _ = line.finish(count: 30, alreadyThere: 0, itemIDs: [], screenshots: 7)
        XCTAssertEqual(line.importedCount, 30)
        XCTAssertEqual(line.screenshotCount, 7)
        let withSkippedScreenshots: String = localizedFixture(
            english: "Imported 30 photos · 7 screenshots skipped",
            german: "30 Fotos importiert · 7 Bildschirmfotos übersprungen",
            simplifiedChinese: "导入了 30 张 · 跳过了 7 张截图"
        )
        let withoutSkippedScreenshots: String = localizedFixture(
            english: "Imported 30 photos",
            german: "30 Fotos importiert",
            simplifiedChinese: "导入了 30 张"
        )
        XCTAssertEqual(
            FolderImportStatusRows.summary(line.imported, count: line.importedCount, alreadyThere: 0, screenshots: line.screenshotCount),
            withSkippedScreenshots
        )
        XCTAssertEqual(
            FolderImportStatusRows.summary(line.imported, count: 30, alreadyThere: 0),
            withoutSkippedScreenshots
        )
    }

    func testAFolderOfUnreadableFilesAndScreenshotsSaysBoth() throws {
        var line = ImportController.Line()
        let files: [URL] = [URL(fileURLWithPath: "/synthetic/junk/a.jpg"), URL(fileURLWithPath: "/synthetic/junk/b.jpg")]
        _ = line.add([(job: .folder(URL(fileURLWithPath: "/synthetic/junk")), name: "junk")])
        _ = line.finish(count: 0, alreadyThere: 0, itemIDs: [], screenshots: 3, unreadable: files)
        let leftOut: ImportController.Line.LeftOut = try XCTUnwrap(line.leftOut.first)
        XCTAssertEqual(leftOut.unreadable, files)
        XCTAssertEqual(leftOut.screenshots, 3)
        XCTAssertEqual(
            FolderImportStatusRows.leftOutText(leftOut),
            localizedFixture(
                english: "None of the 2 files in “junk” can be read (they aren't photos, or they're damaged), so nothing was imported · 3 screenshots skipped",
                german: "Keine der 2 Dateien in „junk“ lässt sich lesen (sie sind keine Fotos oder beschädigt), daher wurde nichts importiert · 3 Bildschirmfotos übersprungen",
                simplifiedChinese: "「junk」里的 2 个文件都读不了（不是照片，或者已经损坏），没有导入 · 跳过了 3 张截图"
            )
        )
    }

    func testShowingInTheFinderOpensOnlyTheFirstFewFolders() {
        let files: [URL] = (1...8).flatMap { (folder: Int) -> [URL] in
            [URL(fileURLWithPath: "/synthetic/\(folder)/a.jpg"), URL(fileURLWithPath: "/synthetic/\(folder)/b.jpg")]
        }
        let shown: [URL] = ImportController.toShowInFinder(files, folders: 3)
        XCTAssertEqual(shown, Array(files.prefix(6)))
    }

    // MARK: - Helpers

    /// Full literal expected text for each supported app language. Keeping
    /// the fixtures independent of the production localization keys lets
    /// these assertions catch missing names and incorrect counts.
    private func localizedFixture(english: String, german: String, simplifiedChinese: String) -> String {
        switch Bundle.main.preferredLocalizations.first {
        case "de": german
        case "zh-Hans": simplifiedChinese
        default: english
        }
    }

    /// `photos` synthetic JPEGs and `unreadable` files of random bytes named
    /// like photos, in a folder named `name`.
    private func makeFolder(named name: String, photos: Int, unreadable: Int) throws -> URL {
        let parent: URL = try SyntheticMediaFixture.makeFolder()
        addTeardownBlock { SyntheticMediaFixture.removeFolder(parent) }
        let folder: URL = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<photos {
            try SyntheticMediaFixture.writeJPEG(
                at: folder.appendingPathComponent("\(name)-\(index + 1).jpg"),
                date: date.addingTimeInterval(Double(index) * 60),
                marker: index + 1
            )
        }
        for index in 0..<unreadable {
            try randomBytes(30_000).write(to: folder.appendingPathComponent("IMG_900\(index + 1).jpg"))
        }
        return folder
    }

    private func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { (_: Int) -> UInt8 in UInt8.random(in: 0...255, using: &generator) })
    }

    private static func makeImporter(
        resumeStore: ImportResumeStore = ImportResumeStore(directory: nil),
        readMetadata: @escaping @Sendable (URL) async throws -> ImportedMediaMetadata = { (url: URL) async throws -> ImportedMediaMetadata in
            try await MediaMetadataReader().read(url: url)
        }
    ) -> FolderImporter {
        FolderImporter(
            geocoder: UnreadableSyntheticGeocoder(),
            geocodeCache: ImportGeocodeCache(),
            geocodeDelay: { true },
            timeZoneDelay: {},
            resumeStore: resumeStore,
            readMetadata: readMetadata
        )
    }

    private func makeController(_ container: ModelContainer) throws -> ImportController {
        let name: String = "Moments-UnreadableFilesImportTests-\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults(name))
        let controller = ImportController(userDefaults: defaults, makeImporter: { () -> FolderImporter in UnreadableFilesImportTests.makeImporter() })
        controller.configure(container: container, startsBackgroundWork: false)
        return controller
    }

    private func wait(_ controller: ImportController, _ predicate: @escaping (ImportController) -> Bool) async throws {
        for _ in 0..<1_000 {
            if predicate(controller) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the folder imports, state \(controller.state)")
    }
}

/// Counts the reads of a stand-in reader.
private actor ReadCounter {
    private(set) var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

private struct UnreadableSyntheticGeocoder: ImportGeocoder {
    func reverseGeocode(coordinate: MomentsCore.GeoPoint) async throws -> ImportGeocodeResult {
        ImportGeocodeResult(city: "Synthetic City", area: "Synthetic Area", timeZoneIdentifier: "UTC")
    }
}
