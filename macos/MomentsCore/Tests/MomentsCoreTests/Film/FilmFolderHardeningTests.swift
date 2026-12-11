import Foundation
import XCTest
@testable import MomentsCore

/// Verifies per-version script isolation, atomic staging writes, and orphaned
/// chapter film pruning in `FilmFolder`.
final class FilmFolderHardeningTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("film-folder-hardening-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeScript(title: String, shotID: String, subtitle: String) throws -> FilmScript {
        let json = """
        {
          "format": "moments-film-script/1",
          "title": "\(title)",
          "seconds": 2.0,
          "shots": [
            {
              "id": "\(shotID)",
              "part": "day",
              "day": 1,
              "seconds": 2.0,
              "draw": "Scene",
              "subtitles": [{"by": "A", "quote": "m1", "text": "\(subtitle)"}]
            }
          ]
        }
        """
        return try FilmScript(data: Data(json.utf8))
    }

    func testPerVersionScriptsStayIsolatedAcrossMultiModelVersions() throws {
        let folder = FilmFolder(root: root, keptVersions: FilmFolder.multiModelKeptVersions)
        var record = FilmChapterRecord(chapterID: "trip-ab", title: "Harbor", style: "water")

        // Version 1 drawn with Opus script (shot s-opus)
        let opusScript = try makeScript(title: "Harbor", shotID: "s-opus", subtitle: "First model")
        try folder.saveScript(opusScript, for: "trip-ab")
        let v1 = FilmChapterRecord.Version(id: "job-opus", style: "water", madeAt: Date(timeIntervalSince1970: 100), model: "opus", modelLabel: "Opus 5.5")
        record = try folder.addVersion(v1, files: ["film.mp4": Data([1]), "poster.jpg": Data([2]), "source.zip": Data([3])], to: record)

        // Version 2 drawn with Neon script (shot s-neon), overwriting top-level script.json
        let neonScript = try makeScript(title: "Harbor", shotID: "s-neon", subtitle: "Second model")
        try folder.saveScript(neonScript, for: "trip-ab")
        let v2 = FilmChapterRecord.Version(id: "job-neon", style: "water", madeAt: Date(timeIntervalSince1970: 200), model: "gemini-4-neon", modelLabel: "Gemini 4 Neon")
        record = try folder.addVersion(v2, files: ["film.mp4": Data([4]), "poster.jpg": Data([5]), "source.zip": Data([6])], to: record)

        // Each version retains its own script snapshot without cross-contamination.
        XCTAssertEqual(folder.script("trip-ab", version: "job-opus")?.shots.map(\.id), ["s-opus"])
        XCTAssertEqual(folder.script("trip-ab", version: "job-neon")?.shots.map(\.id), ["s-neon"])

        // Legacy versions without a per-version script fall back to top-level script.json.
        try FileManager.default.removeItem(at: folder.scriptURL("trip-ab", version: "job-opus"))
        XCTAssertEqual(folder.script("trip-ab", version: "job-opus")?.shots.map(\.id), ["s-neon"])
    }

    func testAtomicStagingLeavesNoStagingDirectoriesBehind() throws {
        let folder = FilmFolder(root: root)
        var record = FilmChapterRecord(chapterID: "trip-atomic", title: "Atom", style: "flat")
        let v1 = FilmChapterRecord.Version(id: "job1", style: "flat", madeAt: Date(timeIntervalSince1970: 1))
        record = try folder.addVersion(v1, files: ["film.mp4": Data([1, 2])], to: record)

        try folder.keepSample(["style.js": Data("v1".utf8), "style.json": Data(#"{"format":"moments-film-style/1","name":"One","asked":"one","understood":[]}"#.utf8)], for: "trip-atomic")
        try folder.keepSample(["style.js": Data("v2".utf8), "style.json": Data(#"{"format":"moments-film-style/1","name":"Two","asked":"two","understood":[]}"#.utf8)], for: "trip-atomic")
        XCTAssertEqual(folder.sample("trip-atomic")?.name, "Two")

        let styleID = try folder.keepSampleAsStyle("trip-atomic")
        XCTAssertEqual(folder.customStyle(styleID)?.name, "Two")

        try folder.keepNewCharacters(["character.json": Data("c1".utf8)])
        try folder.approveNewCharacters()
        try folder.keepNewCharacters(["character.json": Data("c2".utf8)])
        try folder.approveNewCharacters()
        XCTAssertEqual(folder.approvedCharacter, Data("c2".utf8))

        let chapterEntries = try FileManager.default.contentsOfDirectory(atPath: folder.chapterFolder("trip-atomic").path)
        XCTAssertFalse(chapterEntries.contains { $0.hasPrefix(".staging-") })
        let charEntries = try FileManager.default.contentsOfDirectory(atPath: folder.charactersFolder.path)
        XCTAssertFalse(charEntries.contains { $0.hasPrefix(".staging-") })
    }

    func testPruneOrphanedChaptersRemovesDeletedChaptersAndPreservesActiveAndLongStays() throws {
        let folder = FilmFolder(root: root)
        try folder.save(FilmChapterRecord(chapterID: "kept-trip", title: "Kept", style: "flat"))
        try folder.save(FilmChapterRecord(chapterID: "deleted-trip", title: "Gone", style: "flat"))
        try folder.save(FilmChapterRecord(chapterID: "active-trip", title: "Running", style: "flat", jobID: "j-live", jobKind: .draw))
        try folder.save(FilmChapterRecord(chapterID: "stay.2026-01", title: "Long Stay", style: "flat"))

        let removed = folder.pruneOrphanedChapters(keeping: ["kept-trip"])
        XCTAssertEqual(removed, ["deleted-trip"])
        XCTAssertNotNil(folder.record("kept-trip"))
        XCTAssertNil(folder.record("deleted-trip"))
        XCTAssertNotNil(folder.record("active-trip"), "active runs are never pruned")
        XCTAssertNotNil(folder.record("stay.2026-01"), "dynamic long-stay chapters are preserved")
    }
}
