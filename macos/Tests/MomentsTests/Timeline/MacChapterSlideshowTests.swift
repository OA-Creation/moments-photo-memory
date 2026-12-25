import AppKit
import Foundation
import MomentsCore
import XCTest
@testable import Moments

@MainActor
private final class SilentSpyAudioBackend: SlideshowAudioBackend {
    var playCalls = 0
    var pauseCalls = 0
    var resumeCalls = 0
    var stopCalls = 0

    func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws { playCalls += 1 }
    func pause() { pauseCalls += 1 }
    func resume(volume: Float, fadeIn: TimeInterval) -> Bool { resumeCalls += 1; return true }
    func stop(fadeOut: TimeInterval) { stopCalls += 1 }
}

@MainActor
final class MacChapterSlideshowTests: XCTestCase {
    private func makeSilentPlayer(backend: SilentSpyAudioBackend? = nil) -> (SlideshowAudioPlayer, SilentSpyAudioBackend) {
        let spy = backend ?? SilentSpyAudioBackend()
        let dir = TestDataIsolationGuard.testTempURL("MacChapterSlideshowTests-Audio-\(UUID().uuidString)")
        let player = SlideshowAudioPlayer(
            cacheDirectory: dir,
            backend: spy,
            allowNetworkDownload: false
        )
        return (player, spy)
    }

    private func makeCandidates(count: Int) -> ([SlideshowCandidate], [String: MacSlideshowEntry]) {
        let baseDate = Date(timeIntervalSince1970: 1_760_400_000)
        var candidates: [SlideshowCandidate] = []
        var entries: [String: MacSlideshowEntry] = [:]
        for idx in 0..<count {
            let id = "photo-\(idx)"
            let own = idx % 3 == 0 ? "Walked along Kamo River at sunset \(idx)." : nil
            let partner = idx % 5 == 0 ? "Der Herbstwind war so klar \(idx)." : nil
            candidates.append(SlideshowCandidate(
                id: id,
                isCover: idx == 0,
                isFavorite: idx % 4 == 0,
                ownCaption: own,
                partnerCaption: partner,
                dayKey: "2026-10-\(14 + (idx % 5))"
            ))
            entries[id] = MacSlideshowEntry(
                id: id,
                date: baseDate.addingTimeInterval(Double(idx) * 3600),
                placeLabel: "Kyoto",
                ownCaption: own,
                partnerCaption: partner,
                partnerMemoryID: partner != nil ? "mem-partner-\(idx)" : nil,
                thumbnailSource: nil
            )
        }
        return (candidates, entries)
    }

    func testDefaultsStartOnWarmPaperWithLightsOutToggleAndHighlightsScope() {
        let (candidates, entries) = makeCandidates(count: 36)
        let (player, _) = makeSilentPlayer()
        let model = MacChapterSlideshowModel(
            chapterTitle: "Autumn in Kyoto",
            dateSpan: "Oct 14 – 18, 2026",
            dayCount: 5,
            isTogether: true,
            myName: "Alex",
            partnerName: "Lina",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 18,
            endQuote: "Every street smelled of roasted chestnuts.",
            endPreviewIDs: ["photo-0", "photo-1", "photo-2"],
            reduceMotion: false,
            audioPlayer: player
        )

        XCTAssertFalse(model.lightsOut, "Mac slideshow must start on warm paper by default")
        XCTAssertTrue(model.policy.macSupportsLightsOutToggle)
        XCTAssertEqual(model.scope, .highlights)
        XCTAssertTrue(model.hasMultipleScopes)
        XCTAssertGreaterThanOrEqual(model.highlightsCount, 15)
        XCTAssertLessThanOrEqual(model.highlightsCount, 25)
        XCTAssertEqual(model.allCount, 36)
        XCTAssertTrue(model.isPlaying)
        XCTAssertFalse(model.isAtEnd)
        XCTAssertEqual(model.plan.transitionStyle, .kenBurnsCrossfade)

        model.toggleLightsOut()
        XCTAssertTrue(model.lightsOut)
        XCTAssertTrue(model.controlsVisible)
        model.toggleLightsOut()
        XCTAssertFalse(model.lightsOut)
    }

    func testATurnRemembersItsWayAndWhereTheSlowZoomStood() throws {
        let (candidates, entries) = makeCandidates(count: 6)
        let (player, _) = makeSilentPlayer()
        let start = Date(timeIntervalSince1970: 1_000)
        let model = MacChapterSlideshowModel(
            chapterTitle: "Weekend", dateSpan: nil, dayCount: 2, isTogether: false, myName: "Me", partnerName: "Partner",
            candidates: candidates, entriesByID: entries, memoryCount: 2, endQuote: nil, endPreviewIDs: ["photo-0"],
            reduceMotion: false, audioPlayer: player, now: start
        )
        let dwell: TimeInterval = try XCTUnwrap(model.currentSlide).dwellDuration
        model.togglePlayPause(now: start.addingTimeInterval(dwell / 2))
        model.nextSlide(now: start.addingTimeInterval(dwell * 3))
        XCTAssertFalse(model.turn.goesBack)
        XCTAssertEqual(model.turn.leftAt, 0.5, accuracy: 0.001, "a paused photo stands still")
        XCTAssertEqual(model.turn.leftNumber, 1)
        XCTAssertEqual(model.turn.leftCount, model.slides.count)
        model.previousSlide(now: start.addingTimeInterval(dwell * 4))
        XCTAssertTrue(model.turn.goesBack)
        XCTAssertEqual(model.turn.leftNumber, 2)

        // Another selection: the one leaving keeps the number it had in the old one.
        model.setScope(.all, now: start)
        let count = model.slides.count
        model.setScope(.highlights, now: start)
        XCTAssertEqual(model.turn.leftCount, count)
    }

    func testReduceMotionUsesCrossfadeOnlyTransitionStyle() {
        let (candidates, entries) = makeCandidates(count: 6)
        let (player, _) = makeSilentPlayer()
        let model = MacChapterSlideshowModel(
            chapterTitle: "Weekend",
            dateSpan: nil,
            dayCount: 2,
            isTogether: false,
            myName: "Me",
            partnerName: "Partner",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 2,
            endQuote: nil,
            endPreviewIDs: ["photo-0"],
            reduceMotion: true,
            audioPlayer: player
        )

        XCTAssertEqual(model.plan.transitionStyle, .crossfadeOnly)
    }

    func testPlaybackPauseResumeAdvanceEndPageAndReplay() throws {
        let (candidates, entries) = makeCandidates(count: 2)
        let (player, backend) = makeSilentPlayer()
        let guitar = try XCTUnwrap(player.cachedFileURL(for: .acousticGuitar))
        try FileManager.default.createDirectory(at: player.cacheDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: player.cacheDirectory) }
        try Data([0]).write(to: guitar)
        let t0 = Date(timeIntervalSince1970: 1_760_500_000)
        let model = MacChapterSlideshowModel(
            chapterTitle: "Short Trip",
            dateSpan: "Oct 14 – 15",
            dayCount: 2,
            isTogether: true,
            myName: "Alex",
            partnerName: "Lina",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 2,
            endQuote: "Great weekend.",
            endPreviewIDs: ["photo-0", "photo-1"],
            reduceMotion: false,
            audioPlayer: player,
            now: t0
        )

        let firstDwell = model.slides[0].dwellDuration
        XCTAssertGreaterThan(firstDwell, 4.0)

        // Pause halfway through slide 0 and verify elapsed time freezes while paused.
        let tHalf = t0.addingTimeInterval(firstDwell / 2.0)
        model.togglePlayPause(now: tHalf)
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.canHideControls)
        XCTAssertEqual(model.elapsedOnCurrentSlide(at: tHalf.addingTimeInterval(10)), firstDwell / 2.0, accuracy: 0.01)

        model.selectTrack(.acousticGuitar)
        XCTAssertEqual(player.selectedTrack, .acousticGuitar)
        XCTAssertEqual(backend.playCalls, 0)

        // Resume and advance past remaining dwell duration onto slide 1.
        let tResume = tHalf.addingTimeInterval(10)
        model.togglePlayPause(now: tResume)
        XCTAssertEqual(player.state, .playing(.acousticGuitar))
        XCTAssertEqual(backend.playCalls, 1)
        XCTAssertTrue(model.isPlaying)
        model.advanceIfElapsed(at: tResume.addingTimeInterval(firstDwell / 2.0 + 0.1))
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertFalse(model.isAtEnd)

        // Stepping past the last slide enters the warm end page cleanly.
        model.nextSlide(now: tResume.addingTimeInterval(firstDwell + 1))
        XCTAssertTrue(model.isAtEnd)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.controlsVisible)
        XCTAssertFalse(model.canHideControls)

        // Previous from end page returns to the final slide.
        model.previousSlide(now: tResume.addingTimeInterval(firstDwell + 2))
        XCTAssertFalse(model.isAtEnd)
        XCTAssertEqual(model.currentIndex, 1)

        // Replay resets cleanly to slide 0 and resumes playing.
        model.nextSlide(now: tResume.addingTimeInterval(firstDwell + 3))
        XCTAssertTrue(model.isAtEnd)
        model.replay(now: tResume.addingTimeInterval(firstDwell + 4))
        XCTAssertFalse(model.isAtEnd)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.currentIndex, 0)
    }

    func testPreviousOnFirstSlideDoesNotResetAutoplayDeadline() throws {
        let (candidates, entries) = makeCandidates(count: 2)
        let (player, _) = makeSilentPlayer()
        let t0 = Date(timeIntervalSince1970: 1_760_510_000)
        let model = MacChapterSlideshowModel(
            chapterTitle: "First Slide",
            dateSpan: nil,
            dayCount: 1,
            isTogether: false,
            myName: "Alex",
            partnerName: "Lina",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 0,
            endQuote: nil,
            endPreviewIDs: ["photo-0"],
            reduceMotion: false,
            audioPlayer: player,
            now: t0
        )

        let firstDwell = try XCTUnwrap(model.currentSlide?.dwellDuration)
        model.previousSlide(now: t0.addingTimeInterval(firstDwell / 2))
        model.advanceIfElapsed(at: t0.addingTimeInterval(firstDwell + 0.1))

        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertFalse(model.isAtEnd)
    }

    func testScopeSwitchPreservesCurrentPhotoWhenPresent() {
        let (candidates, entries) = makeCandidates(count: 35)
        let (player, _) = makeSilentPlayer()
        let model = MacChapterSlideshowModel(
            chapterTitle: "Long Trip",
            dateSpan: nil,
            dayCount: 5,
            isTogether: true,
            myName: "Alex",
            partnerName: "Lina",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 10,
            endQuote: nil,
            endPreviewIDs: ["photo-0"],
            reduceMotion: false,
            audioPlayer: player
        )

        model.nextSlide()
        let activeID = model.currentSlide?.id
        XCTAssertNotNil(activeID)

        model.setScope(.all)
        XCTAssertEqual(model.scope, .all)
        XCTAssertEqual(model.currentSlide?.id, activeID, "Switching to All should keep the viewer on the same photo")

        model.setScope(.highlights)
        XCTAssertEqual(model.scope, .highlights)
        XCTAssertEqual(model.currentSlide?.id, activeID)
    }

    func testImmersionHidesControlsOnlyWhilePlaying() {
        let (candidates, entries) = makeCandidates(count: 3)
        let (player, _) = makeSilentPlayer()
        let model = MacChapterSlideshowModel(
            chapterTitle: "Immersion",
            dateSpan: nil,
            dayCount: 1,
            isTogether: false,
            myName: "Me",
            partnerName: "Partner",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 0,
            endQuote: nil,
            endPreviewIDs: ["photo-0"],
            reduceMotion: false,
            audioPlayer: player
        )

        XCTAssertTrue(model.canHideControls)
        model.hideControlsIfIdle()
        XCTAssertFalse(model.controlsVisible)

        model.noteActivity()
        XCTAssertTrue(model.controlsVisible)

        model.togglePlayPause()
        XCTAssertFalse(model.canHideControls)
        model.hideControlsIfIdle()
        XCTAssertTrue(model.controlsVisible, "Paused slideshow must never auto-hide controls")
    }

    func testImmersionHidesCursorOnlyWhilePlayingAndKeyAndBlocksWhileAirPlayOpen() {
        let (candidates, entries) = makeCandidates(count: 3)
        let (player, _) = makeSilentPlayer()
        let model = MacChapterSlideshowModel(
            chapterTitle: "AirPlay Immersion",
            dateSpan: nil,
            dayCount: 1,
            isTogether: false,
            myName: "Me",
            partnerName: "Partner",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 0,
            endQuote: nil,
            endPreviewIDs: ["photo-0"],
            reduceMotion: false,
            audioPlayer: player
        )

        XCTAssertFalse(model.shouldHideCursor)
        model.hideControlsIfIdle()
        XCTAssertFalse(model.controlsVisible)
        XCTAssertTrue(model.shouldHideCursor, "Cursor must hide during active playback immersion when window is key")

        model.setWindowKey(false)
        XCTAssertFalse(model.shouldHideCursor, "Cursor must not stay hidden after resigning key")
        XCTAssertTrue(model.controlsVisible)

        model.setWindowKey(true)
        model.setAirPlayPickerPresented(true)
        XCTAssertFalse(model.canHideControls, "Controls must not hide while AirPlay route picker is open")
        model.hideControlsIfIdle()
        XCTAssertTrue(model.controlsVisible)
        XCTAssertFalse(model.shouldHideCursor)

        model.setAirPlayPickerPresented(false)
        XCTAssertTrue(model.canHideControls)
        model.hideControlsIfIdle()
        XCTAssertFalse(model.controlsVisible)
        XCTAssertTrue(model.shouldHideCursor)

        model.togglePlayPause()
        XCTAssertTrue(model.controlsVisible)
        XCTAssertFalse(model.shouldHideCursor, "Paused slideshow must keep cursor visible")
    }

    func testStageLayoutExpandsInImmersionAndKeepsFourByThreeAspect() {
        let size = CGSize(width: 900, height: 600)
        let withChrome = ChapterSlideshowMacPolicy.stageLayout(in: size, controlsVisible: true, hasCaption: true)
        let immersed = ChapterSlideshowMacPolicy.stageLayout(in: size, controlsVisible: false, hasCaption: true)

        XCTAssertEqual(withChrome.photoWidth / withChrome.photoHeight, 4.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(immersed.photoWidth / immersed.photoHeight, 4.0 / 3.0, accuracy: 0.001)
        XCTAssertGreaterThan(immersed.photoHeight, withChrome.photoHeight)
        XCTAssertLessThan(immersed.topReserve, withChrome.topReserve)
        XCTAssertLessThan(immersed.bottomReserve, withChrome.bottomReserve)
        XCTAssertLessThanOrEqual(withChrome.captionMaxWidth, size.width)
    }

    func testStopHaltsPlaybackAudioAndImmersionLifecycle() {
        let (candidates, entries) = makeCandidates(count: 3)
        let (player, spy) = makeSilentPlayer()
        let t0 = Date(timeIntervalSince1970: 1_760_600_000)
        let model = MacChapterSlideshowModel(
            chapterTitle: "Lifecycle Stop",
            dateSpan: nil,
            dayCount: 1,
            isTogether: false,
            myName: "Me",
            partnerName: "Partner",
            candidates: candidates,
            entriesByID: entries,
            memoryCount: 0,
            endQuote: nil,
            endPreviewIDs: ["photo-0"],
            reduceMotion: false,
            audioPlayer: player,
            now: t0
        )

        model.isNativeFullScreen = true
        model.hideControlsIfIdle()
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.shouldHideCursor)

        let tStop = t0.addingTimeInterval(2.0)
        model.stop(now: tStop)

        XCTAssertFalse(model.isPlaying, "Closing slideshow must halt playback")
        XCTAssertFalse(model.canHideControls)
        XCTAssertTrue(model.controlsVisible)
        XCTAssertFalse(model.shouldHideCursor)
        XCTAssertFalse(model.isNativeFullScreen)
        XCTAssertFalse(model.isAirPlayPickerPresented)
        XCTAssertGreaterThanOrEqual(spy.stopCalls, 1, "Closing slideshow must stop background audio")
        XCTAssertEqual(model.elapsedOnCurrentSlide(at: tStop.addingTimeInterval(30)), 2.0, accuracy: 0.01)
        model.advanceIfElapsed(at: tStop.addingTimeInterval(60))
        XCTAssertEqual(model.currentIndex, 0, "Stopped slideshow must never auto-advance")
    }

    func testSongDurations() {
        XCTAssertEqual(SlideshowOwnMusic.durationText(222.4), "3:42")
        XCTAssertEqual(SlideshowOwnMusic.durationText(3_725), "1:02:05")
    }

    func testPhotosWaitWhileTheSongListCoversThemAndOnlyThen() {
        let (candidates, entries) = makeCandidates(count: 3)
        let t0 = Date(timeIntervalSince1970: 1_760_600_000)
        let model = MacChapterSlideshowModel(
            chapterTitle: "Own music", dateSpan: nil, dayCount: 1, isTogether: false, myName: "Me", partnerName: "Partner",
            candidates: candidates, entriesByID: entries, memoryCount: 0, endQuote: nil, endPreviewIDs: ["photo-0"],
            reduceMotion: false, audioPlayer: makeSilentPlayer().0, now: t0
        )
        model.ownMusicCovers(true, now: t0.addingTimeInterval(1))
        XCTAssertFalse(model.isPlaying)
        model.ownMusicCovers(false, now: t0.addingTimeInterval(60))
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.elapsedOnCurrentSlide(at: t0.addingTimeInterval(60)), 1, accuracy: 0.01)

        // Paused by the person: closing the list does not start the photos.
        model.togglePlayPause(now: t0.addingTimeInterval(61))
        model.ownMusicCovers(true, now: t0.addingTimeInterval(62))
        model.ownMusicCovers(false, now: t0.addingTimeInterval(63))
        XCTAssertFalse(model.isPlaying)
    }

    func testKeyboardShortcutsIgnoreCommandOptionAndControlModifiers() {
        XCTAssertEqual(ChapterSlideshowKeyAction.resolve(keyCode: 53, charactersIgnoringModifiers: "\u{1b}", modifierFlags: []), .dismiss)
        XCTAssertEqual(ChapterSlideshowKeyAction.resolve(keyCode: 49, charactersIgnoringModifiers: " ", modifierFlags: []), .togglePlayPause)
        XCTAssertEqual(ChapterSlideshowKeyAction.resolve(keyCode: 123, charactersIgnoringModifiers: nil, modifierFlags: []), .previousSlide)
        XCTAssertEqual(ChapterSlideshowKeyAction.resolve(keyCode: 124, charactersIgnoringModifiers: nil, modifierFlags: []), .nextSlide)
        XCTAssertEqual(ChapterSlideshowKeyAction.resolve(keyCode: 46, charactersIgnoringModifiers: "m", modifierFlags: []), .toggleMute)
        XCTAssertEqual(ChapterSlideshowKeyAction.resolve(keyCode: 37, charactersIgnoringModifiers: "l", modifierFlags: []), .toggleLightsOut)

        // System shortcuts with Command, Option, or Control modifiers must pass through untouched.
        XCTAssertNil(ChapterSlideshowKeyAction.resolve(keyCode: 46, charactersIgnoringModifiers: "m", modifierFlags: [.command]))
        XCTAssertNil(ChapterSlideshowKeyAction.resolve(keyCode: 37, charactersIgnoringModifiers: "l", modifierFlags: [.command]))
        XCTAssertNil(ChapterSlideshowKeyAction.resolve(keyCode: 49, charactersIgnoringModifiers: " ", modifierFlags: [.command]))
        XCTAssertNil(ChapterSlideshowKeyAction.resolve(keyCode: 123, charactersIgnoringModifiers: nil, modifierFlags: [.option]))
        XCTAssertNil(ChapterSlideshowKeyAction.resolve(keyCode: 124, charactersIgnoringModifiers: nil, modifierFlags: [.control]))
        XCTAssertNil(ChapterSlideshowKeyAction.resolve(keyCode: 53, charactersIgnoringModifiers: "\u{1b}", modifierFlags: [.command]))
    }

    func testBuildInputsPrioritizesCoverTripQuoteAndOurPeople() {
        let baseDate = Date(timeIntervalSince1970: 1_760_400_000)
        let itemA = MediaItem(id: "a", captureDate: baseDate, isScreenshot: false, title: "A")
        let itemB = MediaItem(id: "b", captureDate: baseDate.addingTimeInterval(3600), isScreenshot: false, title: "B")
        let itemC = MediaItem(id: "c", captureDate: baseDate.addingTimeInterval(7200), isScreenshot: true, title: "C")

        let snapA = TimelineItemSnapshot(
            id: "a", date: baseDate, placeHint: "Arashiyama",
            memories: [TimelineMemorySnippet(id: "a-m0", text: "Morning mist", authorRaw: "me", isOwn: true, memoryID: "m1")],
            dayKey: "2026-10-14"
        )
        let snapB = TimelineItemSnapshot(
            id: "b", date: baseDate.addingTimeInterval(3600), placeHint: "Kamo River",
            memories: [TimelineMemorySnippet(id: "b-m0", text: "Warm cocoa", authorRaw: "partner", isOwn: false, memoryID: "m2")],
            dayKey: "2026-10-14"
        )
        let snapC = TimelineItemSnapshot(id: "c", date: baseDate.addingTimeInterval(7200), dayKey: "2026-10-14")

        let place = TimelinePlace(id: "p1", date: baseDate, name: "Kyoto", cityName: "Kyoto", items: [snapA, snapB, snapC])
        let day = TimelineDay(id: "d1", date: baseDate, events: [.place(place)], memoryKey: "2026-10-14")
        let trip = TimelineTrip(id: "trip-1", name: "Kyoto", days: [day], startDate: baseDate)
        let tripMemory = CollectionMemory(scope: .trip, scopeKey: "trip-1", text: "Best autumn walk together.", authorAccountID: MomentsAccount.localID)
        let relations = PersonRelations(stored: ["p-me": PersonRelation.kind(.me).storedValue, "p-partner": PersonRelation.kind(.partner).storedValue])

        let built = MacChapterSlideshowModel.buildInputs(
            trip: trip,
            coverID: "b",
            itemByID: ["a": itemA, "b": itemB, "c": itemC],
            collectionMemories: [tripMemory],
            shortlistIDs: ["a"],
            personIDsByPhoto: ["b": ["p-me", "p-partner"]],
            relations: relations,
            stackIDForPhoto: { $0 == "a" ? "stack-1" : nil }
        )

        XCTAssertEqual(built.candidates.count, 3)
        XCTAssertEqual(built.candidates[0].stackKey, "stack-1")
        XCTAssertTrue(built.candidates[0].isCoverCandidate)
        XCTAssertTrue(built.candidates[1].isCover)
        XCTAssertEqual(built.candidates[1].ourPeople, 2)
        XCTAssertTrue(built.candidates[2].isScreenshot)
        XCTAssertEqual(built.memoryCount, 3)
        XCTAssertEqual(built.endQuote, "Best autumn walk together.")
        XCTAssertEqual(built.endPreviewIDs, ["b", "a", "c"])
        XCTAssertEqual(built.entriesByID["b"]?.partnerMemoryID, "m2")
    }

    func testReviewCatalogHasTrilingualSlideshowStrings() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Timeline
            .deletingLastPathComponent() // MomentsTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .appendingPathComponent("Sources/Moments/Resources/Review.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: [String: Any]])

        let requiredKeys = [
            "Play Slideshow",
            "End Slideshow",
            "Lights Off",
            "Lights On",
            "Paced to memories · instant local playback",
            "Background Music",
            "Light Piano",
            "Acoustic Guitar",
            "Gentle Rain",
            "Mute (visuals only)",
            "Muted",
            "AirPlay",
            "Back to Chapter",
            "Play Again",
            "%lld days",
            "%lld shared memories",
            "%lld memories",
            "Highlights (%lld)",
            "All (%lld)",
        ]

        for key in requiredKeys {
            let entry = try XCTUnwrap(strings[key], "Missing key '\(key)' in Review.xcstrings")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], "Missing localizations for '\(key)'")
            XCTAssertNotNil(localizations["zh-Hans"], "Missing zh-Hans for '\(key)'")
            XCTAssertNotNil(localizations["de"], "Missing de for '\(key)'")
        }
    }
}
