import Foundation
import XCTest
@testable import MomentsCore

/// The progress row's steps, and where a Mac keeps films and characters.
final class FilmStageTests: XCTestCase {
    private func job(_ kind: FilmJob.Kind, _ status: FilmJob.Status, step: String? = nil, text: String? = nil, by: String? = nil) -> FilmJob {
        FilmJob(id: "j1", kind: kind, status: status, step: step, text: text, outputs: [], requests: [], by: by)
    }

    func testAScriptRunGoesPreparingWritingThenReview() {
        XCTAssertEqual(FilmStage.of(job(.script, .new), isOwner: true), .preparing)
        XCTAssertEqual(FilmStage.of(job(.script, .queued), isOwner: true), .preparing)
        XCTAssertEqual(FilmStage.of(job(.script, .running, step: "preparing"), isOwner: true), .preparing)
        XCTAssertEqual(FilmStage.of(job(.script, .running, step: "script"), isOwner: true), .writing)
        XCTAssertEqual(FilmStage.of(job(.script, .done), isOwner: true), .review)
        XCTAssertEqual(FilmStage.of(job(.script, .done), isOwner: true).step, .review)
    }

    func testADrawRunStartsAtDrawing() {
        XCTAssertEqual(FilmStage.of(job(.draw, .queued), isOwner: false), .drawing(nil))
        XCTAssertEqual(FilmStage.of(job(.draw, .running, step: "drawing", text: "12/30"), isOwner: false), .drawing("12/30"))
        XCTAssertEqual(FilmStage.of(job(.draw, .running, step: "checking"), isOwner: false).step, .drawing)
        XCTAssertEqual(FilmStage.of(job(.draw, .running, step: "encoding"), isOwner: false), .encoding)
        XCTAssertEqual(FilmStage.of(job(.draw, .done), isOwner: false), .finished)
        XCTAssertNil(FilmStage.finished.step)
    }

    func testOnlyTheOwnerSeesThatThePartnersJobWaits() {
        XCTAssertEqual(FilmStage.of(job(.script, .waiting, by: "partner"), isOwner: true), .waitingForYes)
        // The relay shows the partner `preparing`; even a stray `waiting` reads as preparing on her Mac.
        XCTAssertEqual(FilmStage.of(job(.script, .preparing), isOwner: false), .preparing)
        XCTAssertEqual(FilmStage.of(job(.script, .waiting), isOwner: false), .preparing)
    }

    func testAFailedRunSaysWhatToStartAgain() {
        XCTAssertEqual(FilmStage.of(job(.draw, .failed), isOwner: true), .failed(retry: .draw))
        XCTAssertEqual(FilmStage.of(job(.script, .failed), isOwner: false), .failed(retry: .script))
    }
}

final class FilmFolderTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("film-folder-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testARecordIsKeptBetweenLaunches() throws {
        let folder = FilmFolder(root: root)
        XCTAssertNil(folder.record("trip-1"))
        let record = FilmChapterRecord(chapterID: "trip-1", title: "雨城三日", style: "flat", note: "猫", jobID: "j1", jobKind: .script)
        try folder.save(record)
        XCTAssertEqual(FilmFolder(root: root).record("trip-1"), record)
        XCTAssertEqual(folder.records().map(\.chapterID), ["trip-1"])
    }

    func testOnlyTheNewestThreeFilmsAreKept() throws {
        let folder = FilmFolder(root: root)
        var record = FilmChapterRecord(chapterID: "trip-1", title: "雨城三日", style: "flat")
        for index in 1...4 {
            let version = FilmChapterRecord.Version(id: "job\(index)", style: "flat", madeAt: Date(timeIntervalSince1970: Double(index)))
            record = try folder.addVersion(version, files: ["film.mp4": Data([UInt8(index)]), "poster.jpg": Data([1]), "other.txt": Data([2])], to: record)
        }
        XCTAssertEqual(record.versions.map(\.id), ["job4", "job3", "job2"])
        XCTAssertEqual(folder.record("trip-1")?.versions.map(\.id), ["job4", "job3", "job2"])
        XCTAssertEqual(try Data(contentsOf: folder.filmURL("trip-1", version: "job4")), Data([4]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.versionFolder("trip-1", version: "job1").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.versionFolder("trip-1", version: "job4").appendingPathComponent("other.txt").path))
    }

    func testTheScriptBeingReadIsSaved() throws {
        let folder = FilmFolder(root: root)
        let json = #"{"format":"moments-film-script/1","title":"t","shots":[{"id":"s1","seconds":1,"subtitles":[{"by":"A","quote":"m1","text":"hi"}]}]}"#
        var script = try FilmScript(data: Data(json.utf8))
        script.setSubtitle(shot: "s1", index: 0, text: "hello")
        try folder.saveScript(script, for: "trip-1")
        XCTAssertEqual(folder.script("trip-1")?.shots.first?.subtitles.first?.text, "hello")
        XCTAssertNil(folder.script("trip-1")?.shots.first?.subtitles.first?.quote)
    }

    func testANewCharacterCardWaitsThenReplacesTheOldOne() throws {
        let folder = FilmFolder(root: root)
        XCTAssertNil(folder.approvedCharacter)
        try folder.keepNewCharacters(["character.json": Data("v1".utf8), "poster.jpg": Data([1])])
        XCTAssertTrue(folder.characters.waitingForYes)
        XCTAssertNil(folder.approvedCharacter)
        try folder.approveNewCharacters()
        XCTAssertEqual(folder.approvedCharacter, Data("v1".utf8))
        XCTAssertFalse(folder.characters.waitingForYes)

        try folder.keepNewCharacters(["character.json": Data("v2".utf8)])
        XCTAssertEqual(folder.approvedCharacter, Data("v1".utf8), "the old card is used until someone says yes")
        try folder.approveNewCharacters()
        XCTAssertEqual(folder.approvedCharacter, Data("v2".utf8))
        let previous = folder.charactersFolder.appendingPathComponent("previous/character.json")
        XCTAssertEqual(try Data(contentsOf: previous), Data("v1".utf8))
    }

    func testIdsCannotLeaveTheFolder() {
        XCTAssertEqual(FilmFolder.safeName("../../etc"), "______etc")
        XCTAssertEqual(FilmFolder.safeName(""), "_")
        XCTAssertTrue(FilmFolder(root: root).chapterFolder("../x").path.hasPrefix(root.path))
    }

    func testVersionModelMetadataPersistsAndDecodesLegacyRecordsWithoutModel() throws {
        let folder = FilmFolder(root: root, keptVersions: FilmFolder.multiModelKeptVersions)
        let legacyJSON = #"""
        {
          "chapterID": "legacy-trip",
          "title": "旧篇章",
          "style": "water",
          "byPartner": false,
          "scriptReady": false,
          "sampleReady": false,
          "photos": {},
          "versions": [
            { "id": "oldjob1", "style": "water", "madeAt": 1700000000000, "seconds": 48, "number": 1 }
          ]
        }
        """#
        let recordURL = folder.chapterFolder("legacy-trip").appendingPathComponent("record.json")
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacyJSON.utf8).write(to: recordURL)

        let decoded = try XCTUnwrap(folder.record("legacy-trip"))
        XCTAssertNil(decoded.model)
        XCTAssertNil(decoded.modelLabel)
        XCTAssertEqual(decoded.versions.count, 1)
        XCTAssertNil(decoded.versions.first?.model)
        XCTAssertNil(decoded.versions.first?.modelLabel)

        let tagged = FilmChapterRecord.Version(
            id: "newjob2",
            style: "water",
            madeAt: Date(timeIntervalSince1970: 1_700_000_100),
            seconds: 50,
            model: "gemini-4-neon",
            modelLabel: "Gemini 4 Neon"
        )
        var updated = decoded
        updated.model = "gemini-4-neon"
        updated.modelLabel = "Gemini 4 Neon"
        let saved = try folder.addVersion(tagged, files: ["film.mp4": Data([9])], to: updated)
        XCTAssertEqual(saved.versions.first?.number, 2)
        XCTAssertEqual(saved.versions.first?.model, "gemini-4-neon")
        XCTAssertEqual(saved.versions.first?.modelLabel, "Gemini 4 Neon")
        let reloaded = try XCTUnwrap(folder.record("legacy-trip"))
        XCTAssertEqual(reloaded.model, "gemini-4-neon")
        XCTAssertEqual(reloaded.modelLabel, "Gemini 4 Neon")
        XCTAssertEqual(reloaded.versions.first?.modelLabel, "Gemini 4 Neon")
        XCTAssertNil(reloaded.versions.last?.modelLabel)
    }

    func testMultiModelFolderKeepsUpToSixVersions() throws {
        let folder = FilmFolder(root: root, keptVersions: FilmFolder.multiModelKeptVersions)
        XCTAssertEqual(FilmFolder.multiModelKeptVersions, 6)
        var record = FilmChapterRecord(chapterID: "trip-ab", title: "雨城三日", style: "water")
        for index in 1...7 {
            let isNeon = index.isMultiple(of: 2)
            let version = FilmChapterRecord.Version(
                id: "job\(index)",
                style: "water",
                madeAt: Date(timeIntervalSince1970: Double(index)),
                model: isNeon ? "gemini-4-neon" : "opus",
                modelLabel: isNeon ? "Gemini 4 Neon" : "Opus 5.5"
            )
            record = try folder.addVersion(version, files: ["film.mp4": Data([UInt8(index)])], to: record)
        }
        XCTAssertEqual(record.versions.map(\.id), ["job7", "job6", "job5", "job4", "job3", "job2"])
        XCTAssertEqual(folder.record("trip-ab")?.versions.map(\.id), ["job7", "job6", "job5", "job4", "job3", "job2"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.versionFolder("trip-ab", version: "job1").path))
        XCTAssertEqual(record.versions.first?.modelLabel, "Opus 5.5")
        XCTAssertEqual(record.versions[1].modelLabel, "Gemini 4 Neon")
    }
}
