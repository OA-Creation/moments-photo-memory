import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Headless unit tests covering Item 85 Wave 1 P2 Chapter Film upgrades:
/// A-20 (A/B version pills, timestamp inheritance, hotkeys, Restyle/Revise pre-highlight),
/// C-04 (Side-by-Side sync player & audio mute invariant),
/// A-21 (Packaging progress/cancel, relay pause banner, Stop Waiting, Settings Characters Redraw),
/// A-22 (Script sheet model switcher & partner-side thumbnail resolution),
/// B-09 (Cast default model & unified autoConfirm copy),
/// C-11 (FilmPackager unorganized PhotoNote packaging with strict deduplication).
@MainActor
final class FilmEvolutionP2Tests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmP2Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - A-20: A/B Version Pills, Clamped Timestamp, Hotkeys & Restyle/Revise Pre-highlight

    func testABVersionPillsVisibilityOrderingHotkeysAndLabels() {
        XCTAssertFalse(FilmABPlayback.shouldShowVersionPills(versionCount: 0))
        XCTAssertFalse(FilmABPlayback.shouldShowVersionPills(versionCount: 1))
        for count in 2...6 {
            XCTAssertTrue(FilmABPlayback.shouldShowVersionPills(versionCount: count), "\(count) versions should show direct pills")
        }
        XCTAssertFalse(FilmABPlayback.shouldShowVersionPills(versionCount: 7), ">6 versions fall back to compact menu")

        // Record stores versions newest-first; pills & ⌘1–⌘6 map chronologically (V1 left -> V3 right).
        let v3 = FilmChapterRecord.Version(id: "j3", style: "water", madeAt: Date(timeIntervalSince1970: 300), seconds: 48.2, number: 3, model: "gemini-4-neon", modelLabel: "Gemini 4 Neon")
        let v2 = FilmChapterRecord.Version(id: "j2", style: "flat", madeAt: Date(timeIntervalSince1970: 200), seconds: 52.0, number: 2, model: "opus", modelLabel: "Opus 5.5")
        let v1 = FilmChapterRecord.Version(id: "j1", style: "crayon", madeAt: Date(timeIntervalSince1970: 100), seconds: 45.0, number: 1)
        let newestFirst = [v3, v2, v1]

        let ordered = FilmABPlayback.orderedVersionsForPills(newestFirst)
        XCTAssertEqual(ordered.map(\.id), ["j1", "j2", "j3"])
        XCTAssertEqual(FilmABPlayback.versionID(forShortcutIndex: 1, in: newestFirst), "j1")
        XCTAssertEqual(FilmABPlayback.versionID(forShortcutIndex: 2, in: newestFirst), "j2")
        XCTAssertEqual(FilmABPlayback.versionID(forShortcutIndex: 3, in: newestFirst), "j3")
        XCTAssertNil(FilmABPlayback.versionID(forShortcutIndex: 4, in: newestFirst))
        XCTAssertNil(FilmABPlayback.versionID(forShortcutIndex: 0, in: newestFirst))
        XCTAssertNil(FilmABPlayback.versionID(forShortcutIndex: 1, in: [v1]))

        XCTAssertEqual(FilmABPlayback.pillLabel(for: v3, fallbackNumber: 3), "V3 · Gemini 4 Neon · 48s")
        XCTAssertEqual(FilmABPlayback.pillLabel(for: v1, fallbackNumber: 1), "V1 · \(FilmStyle.name("crayon")) · 45s")
    }

    func testABPlaybackClampedTimeAndRestyleSelectionPreHighlight() {
        let mid = FilmABPlayback.clampedTime(
            CMTime(seconds: 18.5, preferredTimescale: 600),
            targetDuration: CMTime(seconds: 50.0, preferredTimescale: 600)
        )
        XCTAssertEqual(mid.seconds, 18.5, accuracy: 0.01)

        // Switching from a 55s version at 52s to a shorter 40s version clamps cleanly inside target duration.
        let clamped = FilmABPlayback.clampedTime(
            CMTime(seconds: 52.0, preferredTimescale: 600),
            targetDuration: CMTime(seconds: 40.0, preferredTimescale: 600)
        )
        XCTAssertEqual(clamped.seconds, 39.95, accuracy: 0.01)

        XCTAssertEqual(FilmABPlayback.clampedTime(.invalid, targetDuration: CMTime(seconds: 30, preferredTimescale: 600)), .zero)
        XCTAssertEqual(FilmABPlayback.clampedTime(CMTime(seconds: -5, preferredTimescale: 600), targetDuration: CMTime(seconds: 30, preferredTimescale: 600)), .zero)
        XCTAssertEqual(FilmABPlayback.formattedTime(0), "0:00")
        XCTAssertEqual(FilmABPlayback.formattedTime(65.8), "1:05")

        // Restyle & Revise pre-highlight the shown version's style and model.
        let shown = FilmChapterRecord.Version(id: "v2", style: "water", madeAt: .now, number: 2, model: "gemini-4-neon", modelLabel: "Gemini 4 Neon")
        let record = FilmChapterRecord(chapterID: "c1", title: "Rain", style: "flat", model: "opus")
        let initial = FilmRestyleSelection.initial(currentVersion: shown, record: record, effectiveModelID: "opus")
        XCTAssertEqual(initial.styleID, "water")
        XCTAssertEqual(initial.modelID, "gemini-4-neon")

        let fallback = FilmRestyleSelection.initial(currentVersion: nil, record: record, effectiveModelID: "default-m")
        XCTAssertEqual(fallback.styleID, "flat")
        XCTAssertEqual(fallback.modelID, "opus")
    }

    // MARK: - C-04: Side-by-Side Sync Player & Audio Routing

    func testSplitSyncControllerEnforcesSingleAudioSourceAndClampedScrubbing() {
        let v2 = FilmChapterRecord.Version(id: "j2", style: "water", madeAt: .now, seconds: 42, number: 2, model: "gemini-4-neon", modelLabel: "Gemini 4 Neon")
        let v1 = FilmChapterRecord.Version(id: "j1", style: "water", madeAt: .now.addingTimeInterval(-60), seconds: 50, number: 1, model: "opus", modelLabel: "Opus 5.5")
        let pair = FilmABPlayback.defaultComparePair(for: [v2, v1], shownID: "j2")
        XCTAssertEqual(pair?.left, "j1")
        XCTAssertEqual(pair?.right, "j2")

        let left = AVPlayer()
        let right = AVPlayer()
        let controller = FilmSplitSyncController()
        controller.configureForTesting(
            leftVersionID: "j1",
            rightVersionID: "j2",
            leftPlayer: left,
            rightPlayer: right,
            leftDuration: 50,
            rightDuration: 42
        )

        // Default audio comes from Left (A), Right (B) is muted.
        XCTAssertEqual(controller.audioSide, .left)
        XCTAssertFalse(left.isMuted)
        XCTAssertTrue(right.isMuted)

        // Switching audio to B mutes A and unmutes B so tracks never clash.
        controller.setAudioSide(.right)
        XCTAssertTrue(left.isMuted)
        XCTAssertFalse(right.isMuted)

        // Scrubbing clamps cleanly to max(leftDuration, rightDuration).
        XCTAssertEqual(controller.maxDurationSeconds, 50, accuracy: 0.01)
        controller.seek(toSeconds: 25)
        XCTAssertEqual(controller.currentSeconds, 25, accuracy: 0.01)
        controller.seek(toSeconds: 999)
        XCTAssertEqual(controller.currentSeconds, 50, accuracy: 0.01)
        controller.seek(toSeconds: -10)
        XCTAssertEqual(controller.currentSeconds, 0, accuracy: 0.01)

        controller.togglePlayPause()
        XCTAssertTrue(controller.isPlaying)
        controller.togglePlayPause()
        XCTAssertFalse(controller.isPlaying)

        controller.tearDown()
        XCTAssertNil(controller.leftPlayer)
        XCTAssertNil(controller.rightPlayer)
        XCTAssertFalse(controller.isPlaying)
    }

    // MARK: - A-21: Progress Copy, Relay Pause Banner, Stop Waiting & Settings Character Redraw

    func testBannerProgressCopyRelayPauseAndStopWaitingEscapeHatch() async throws {
        let progress = FilmPackager.PackProgress(completed: 12, total: 60, phase: .clearCopies)
        XCTAssertTrue(FilmBannerCopy.preparingDetail(progress: progress, styleName: "Watercolour").contains("12/60"))
        XCTAssertTrue(FilmBannerCopy.characterPreparingDetail(progress: progress).contains("12/60"))

        let relay = FilmRelayStandIn()
        relay.pauseReason = "too-many-wakes"
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))

        let folder = FilmFolder(root: tempRoot.appending(path: "FilmA21", directoryHint: .isDirectory))
        var existingRecord = FilmChapterRecord(chapterID: "c-stuck", title: "Harbour", style: "water")
        existingRecord = try folder.addVersion(
            .init(id: "old-v1", style: "water", madeAt: .now, seconds: 40),
            files: ["film.mp4": Data([1, 2, 3])],
            to: existingRecord
        )
        let stuckJob = try XCTUnwrap(studio.client()).createJob
        let created = try await stuckJob(.init(kind: .draw, title: "Harbour", style: "water", chapter: "c-stuck"))
        existingRecord.jobID = created.id
        existingRecord.jobKind = .draw
        try folder.save(existingRecord)

        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(30))
        // Owner sees relay pause inline on the active chapter banner.
        XCTAssertEqual(director.pauseForBanner(chapterID: "c-stuck")?.reason, "too-many-wakes")

        // Resuming clears the pause banner cleanly.
        await studio.resume()
        XCTAssertNil(director.pauseForBanner(chapterID: "c-stuck"))

        // Stop Waiting escapes the stuck job while preserving previously completed versions.
        await director.stopWaiting(for: "c-stuck")
        XCTAssertNil(director.records["c-stuck"]?.jobID)
        XCTAssertNil(director.stage(for: "c-stuck"))
        XCTAssertEqual(director.records["c-stuck"]?.versions.map(\.id), ["old-v1"])
    }

    func testRedrawCharactersFromSettingsStartsJobWithoutUnlinking() async throws {
        let relay = FilmRelayStandIn()
        relay.models = [
            FilmRelayStatus.Model(id: "opus", label: "Opus 5.5"),
            FilmRelayStatus.Model(id: "gemini-4-neon", label: "Gemini 4 Neon"),
        ]
        relay.defaultModel = "opus"
        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))
        studio.selectModel("gemini-4-neon")

        let folder = FilmFolder(root: tempRoot.appending(path: "FilmRedraw", directoryHint: .isDirectory))
        try folder.keepNewCharacters(["character.json": Data("{}".utf8), "poster.jpg": FilmStandInSamples.poster()])
        try folder.approveNewCharacters()
        var charRecord = folder.characters
        charRecord.note = "Draw: me, partner"
        try folder.save(charRecord)

        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .seconds(30))
        XCTAssertTrue(director.characters.approved)

        // Create an in-memory library with a real JPEG file so FilmPackager.referenceTrip + pack succeed.
        let photoURL = tempRoot.appending(path: "ref-photo.jpg")
        try FilmStandInSamples.poster().write(to: photoURL)
        let bookmark = try photoURL.bookmarkData()

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let noon = Date(timeIntervalSince1970: 1_772_452_800)
        let item = MediaItem(
            id: "ref-photo-1",
            captureDate: noon,
            width: 480,
            height: 270,
            originalBookmarkData: bookmark,
            localDayKey: "2026-03-02"
        )
        let trip = Trip(id: "trip-ref", name: "Autumn Walk", startDate: noon, endDate: noon, items: [item])
        context.insert(item)
        context.insert(trip)
        try context.save()

        await director.redrawCharacters(wish: "longer hair", container: container)
        let jobID = try XCTUnwrap(director.characters.jobID, "redrawCharacters should start a character job")
        XCTAssertNotNil(studio.link, "redrawing characters must not unlink the relay")
        XCTAssertEqual(relay.model(of: jobID), "gemini-4-neon", "character redraw uses Settings default model (B-09)")
        XCTAssertTrue(director.characters.note?.contains("Change: longer hair") == true)

        await director.stopWaitingForCharacters()
        XCTAssertNil(director.characters.jobID)
    }

    // MARK: - A-22: Script Sheet Model Switcher & Partner Thumbnail Resolution

    func testScriptSheetSupportsMixedModelRewriteAndDrawWithoutAlteringSettingsDefault() async throws {
        let relay = FilmRelayStandIn()
        relay.models = [
            FilmRelayStatus.Model(id: "opus", label: "Opus 5.5"),
            FilmRelayStatus.Model(id: "gemini-4-neon", label: "Gemini 4 Neon"),
        ]
        relay.defaultModel = "opus"
        relay.outputs[.script] = ["script.json": Data(FilmStandInSamples.script.utf8)]
        relay.outputs[.draw] = ["film.mp4": Data([1, 2]), "poster.jpg": FilmStandInSamples.poster(), "source.zip": Data([3])]

        let store = FilmStandInStore(relay: relay)
        let studio = FilmStudio(store: store)
        try await studio.join(relay.invite(owner: true))

        let folder = FilmFolder(root: tempRoot.appending(path: "FilmScriptModel", directoryHint: .isDirectory))
        let script = try FilmScript(data: Data(FilmStandInSamples.script.utf8))
        try folder.saveScript(script, for: "c-mix")
        try folder.save(FilmChapterRecord(chapterID: "c-mix", title: "Mix", style: "water", scriptReady: true, model: "opus", modelLabel: "Opus 5.5"))

        let director = FilmDirector(studio: studio, folder: folder, pollInterval: .milliseconds(10))
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let trip = TimelineTrip(id: "c-mix", name: "Mix", days: [], startDate: nil)

        // Rewrite with Opus 5.5 explicitly.
        await director.rewrite(trip, wish: "More sunset shots", model: "opus", container: container)
        let rewriteJob = try XCTUnwrap(director.records["c-mix"]?.jobID)
        XCTAssertEqual(relay.model(of: rewriteJob), "opus")
        for _ in 0..<12 where director.records["c-mix"]?.scriptReady != true { await director.check() }
        XCTAssertEqual(director.records["c-mix"]?.scriptReady, true)

        // Draw the Opus-written script with Gemini 4 Neon (cross-model pipeline).
        await director.draw(trip, script: script, model: "gemini-4-neon", container: container)
        let drawJob = try XCTUnwrap(director.records["c-mix"]?.jobID)
        XCTAssertEqual(relay.model(of: drawJob), "gemini-4-neon")
        XCTAssertNil(studio.selectedModelID, "script sheet model override must not mutate Settings default")
    }

    func testPartnerScriptPhotoResolverFallsBackToOrderedItemsAndSharedPreviews() throws {
        // 1. Explicit record.photos mapping wins when present.
        XCTAssertEqual(
            FilmScriptPhotoResolver.mediaID(
                forPackageKey: "p001",
                recordPhotos: ["p001": "explicit-id"],
                orderedItemIDs: ["ordered-1", "ordered-2"]
            ),
            "explicit-id"
        )

        // 2. Partner Mac with empty record.photos falls back to 1-based package index in trip.orderedItems.
        XCTAssertEqual(
            FilmScriptPhotoResolver.mediaID(
                forPackageKey: "p002",
                recordPhotos: [:],
                orderedItemIDs: ["ordered-1", "ordered-2", "ordered-3"]
            ),
            "ordered-2"
        )
        XCTAssertNil(FilmScriptPhotoResolver.mediaID(forPackageKey: "p009", recordPhotos: [:], orderedItemIDs: ["ordered-1"]))

        // 3. Partner photo without local original resolves its synced SharedPreviewFiles file.
        let previewDir = tempRoot.appending(path: "PartnerPreviews", directoryHint: .isDirectory)
        let previewFiles = SharedPreviewFiles(folder: previewDir)
        let previewURL = try previewFiles.write(FilmStandInSamples.poster(), mediaID: "partner-media-1")

        let sourceFromPreviewOnly = FilmScriptPhotoResolver.thumbnailSource(
            mediaID: "partner-media-1",
            item: nil,
            previewFiles: previewFiles
        )
        XCTAssertEqual(sourceFromPreviewOnly?.id, "partner-media-1")
        XCTAssertEqual(sourceFromPreviewOnly?.sharedPreview?.standardizedFileURL, previewURL.standardizedFileURL)
        XCTAssertEqual(sourceFromPreviewOnly?.isSyncedPhoto, true)

        // 4. Cached thumbnail fallback when preview file is absent.
        let sourceFromCache = FilmScriptPhotoResolver.thumbnailSource(
            mediaID: "cached-media-2",
            item: nil,
            previewFiles: previewFiles,
            hasCachedThumbnail: true
        )
        XCTAssertEqual(sourceFromCache?.id, "cached-media-2")
        XCTAssertNil(
            FilmScriptPhotoResolver.thumbnailSource(
                mediaID: "missing-media-3",
                item: nil,
                previewFiles: previewFiles,
                hasCachedThumbnail: false
            )
        )
    }

    // MARK: - B-09: Unified Auto-Confirm Copy

    func testAutoConfirmCopyIsUnifiedAcrossInviteAndDeviceSettings() {
        let title = FilmSettingsSection.autoConfirmTitle(partnerName: "Xiaolu")
        let detail = FilmSettingsSection.autoConfirmDetail
        XCTAssertTrue(title.contains("Xiaolu"))
        XCTAssertFalse(detail.isEmpty)
    }

    // MARK: - C-11: FilmPackager Unorganized PhotoNote Inclusion & Strict Deduplication

    func testFilmPackagerIncludesUnorganizedPhotoNotesWithoutDuplicatingMemories() throws {
        // Pure helper unit verification covering every deduplication rule.
        let fromAIEnabled = FilmPackager.supplementalPhotoNotes(
            existingMemoryTexts: ["We ate warm ramen by the harbor.\nThe rain stopped at noon."],
            notes: [
                .init(text: "  we ate warm ramen by the harbor. ", isOwn: true, status: .waiting),   // substring duplicate -> skip
                .init(text: "Organized old note", isOwn: true, status: .done),                       // .done with existing memory -> skip
                .init(text: "Bought two umbrellas at the corner shop.", isOwn: true, status: .failed), // distinct unorganized -> keep
                .init(text: "Bought   two umbrellas at the corner shop.", isOwn: true, status: .waiting), // duplicate of kept note -> skip
            ]
        )
        XCTAssertEqual(fromAIEnabled.map(\.text), ["Bought two umbrellas at the corner shop."])

        // AI-disabled user (no authored Memory, only PhotoNote): note is preserved.
        let fromAIDisabled = FilmPackager.supplementalPhotoNotes(
            existingMemoryTexts: [],
            notes: [
                .init(text: "First coffee in Kyoto", isOwn: true, status: .waiting),
                .init(text: "  first coffee in kyoto ", isOwn: true, status: .failed),
            ]
        )
        XCTAssertEqual(fromAIDisabled.map(\.text), ["First coffee in Kyoto"])

        // End-to-end SwiftData integration via FilmPackager.prepare.
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let noon = Date(timeIntervalSince1970: 1_772_452_800)

        let photoNoteOnly = MediaItem(id: "p-note-only", captureDate: noon, width: 1200, height: 800, localDayKey: "2026-03-02")
        let photoBothSame = MediaItem(id: "p-both-same", captureDate: noon.addingTimeInterval(60), width: 1200, height: 800, localDayKey: "2026-03-02")
        let photoBothExtra = MediaItem(id: "p-both-extra", captureDate: noon.addingTimeInterval(120), width: 1200, height: 800, localDayKey: "2026-03-02")
        context.insert(photoNoteOnly)
        context.insert(photoBothSame)
        context.insert(photoBothExtra)

        // Photo 1: no Memory, only an unorganized PhotoNote.
        context.insert(PhotoNote(mediaID: photoNoteOnly.id, text: "Watched ferries cross the bay", status: .waiting))

        // Photo 2: has Memory + identical unorganized PhotoNote (must NOT duplicate).
        let memSame = Memory(text: "Fresh croissants at the pier", mediaItem: photoBothSame)
        context.insert(memSame)
        context.insert(PhotoNote(mediaID: photoBothSame.id, text: "Fresh croissants at the pier", status: .organizing))

        // Photo 3: has Memory + distinct unorganized PhotoNote + .done PhotoNote.
        let memExtra = Memory(text: "Walked up the stone steps", mediaItem: photoBothExtra)
        context.insert(memExtra)
        context.insert(PhotoNote(mediaID: photoBothExtra.id, text: "Saw a sleeping orange cat on the wall", status: .failed))
        context.insert(PhotoNote(mediaID: photoBothExtra.id, text: "Already organized summary", status: .done))
        try context.save()

        let snaps = [photoNoteOnly, photoBothSame, photoBothExtra].map {
            TimelineItemSnapshot(id: $0.id, date: $0.captureDate, tripID: "trip-notes", dayKey: "2026-03-02")
        }
        let source = TimelineSourceTrip(id: "trip-notes", name: "Harbour Notes", itemIDs: snaps.map(\.id))
        let doc = TimelineBuilder(calendar: .current).build(items: snaps, trips: [source])
        let chapter = try XCTUnwrap(doc.trips.first { $0.id == "trip-notes" })

        let prepared = try FilmPackager.prepare(
            chapter, title: "Harbour Notes", kind: "trip", isRelayOwner: true, character: nil,
            container: container, relations: PersonRelations(), knownPlaces: KnownPlaceBook()
        )

        func texts(for mediaID: String) -> [String] {
            prepared.input.memories.compactMap { memory in
                if case .photo(let id) = memory.scope, id == mediaID { return memory.text }
                return nil
            }
        }

        XCTAssertEqual(texts(for: photoNoteOnly.id), ["Watched ferries cross the bay"])
        XCTAssertEqual(prepared.input.photos.first { $0.sourceID == photoNoteOnly.id }?.memoryCount, 1)

        XCTAssertEqual(texts(for: photoBothSame.id), ["Fresh croissants at the pier"], "identical unorganized PhotoNote must not duplicate Memory")
        XCTAssertEqual(prepared.input.photos.first { $0.sourceID == photoBothSame.id }?.memoryCount, 1)

        XCTAssertEqual(
            texts(for: photoBothExtra.id),
            ["Walked up the stone steps", "Saw a sleeping orange cat on the wall"],
            "distinct unorganized PhotoNote is appended while .done PhotoNote is skipped"
        )
        XCTAssertEqual(prepared.input.photos.first { $0.sourceID == photoBothExtra.id }?.memoryCount, 2)
    }
}
