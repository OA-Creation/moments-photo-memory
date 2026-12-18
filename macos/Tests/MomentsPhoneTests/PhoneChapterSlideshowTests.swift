import Foundation
import MomentsCore
import SwiftUI
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Batch 5 SL3 (`PhoneChapterSlideshowModel`, `PhoneChapterSlideshowView`,
/// `PhoneChapterSlideshowButton`, and `Review.xcstrings` slideshow strings).
@MainActor
final class PhoneChapterSlideshowTests: XCTestCase {
    private final class SpyAudioBackend: SlideshowAudioBackend {
        var playedURLs: [URL] = []
        var pauseCount = 0
        var resumeCount = 0
        var stopCount = 0

        func playLooping(fileURL: URL, volume: Float, fadeIn: TimeInterval) throws {
            playedURLs.append(fileURL)
        }

        func pause() { pauseCount += 1 }
        func resume(volume: Float, fadeIn: TimeInterval) -> Bool {
            resumeCount += 1
            return !playedURLs.isEmpty
        }
        func stop(fadeOut: TimeInterval) { stopCount += 1 }
    }

    private func makeTempCacheDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sl3-slideshow-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeTestPlayer(backend: SpyAudioBackend, cachedTracks: [SlideshowTrack] = []) throws -> SlideshowAudioPlayer {
        let cacheDir = try makeTempCacheDir()
        for track in cachedTracks {
            if let asset = SlideshowMusicCatalog.asset(for: track) {
                try Data("fake-audio".utf8).write(to: cacheDir.appendingPathComponent(asset.fileName))
            }
        }
        return SlideshowAudioPlayer(
            isMacPlatform: false,
            cacheDirectory: cacheDir,
            backend: backend,
            allowNetworkDownload: false
        )
    }

    private func makeTrip(photoCount: Int, includeVideo: Bool = false) -> TimelineTrip {
        let baseDate = Date(timeIntervalSince1970: 1_760_400_000) // Oct 2025
        var items: [TimelineItemSnapshot] = []
        for idx in 0..<photoCount {
            let dayIndex = idx / 6
            let date = baseDate.addingTimeInterval(Double(dayIndex * 86_400 + idx * 300))
            let dayKey = String(format: "2025-10-%02d", 14 + dayIndex)
            var memories: [TimelineMemorySnippet] = []
            if idx == 0 {
                memories.append(TimelineMemorySnippet(id: "m-own-0", text: "Evening breeze by the river.", authorRaw: MemoryAuthor.me.rawValue, isOwn: true, memoryID: "mem-own-0"))
                memories.append(TimelineMemorySnippet(id: "m-partner-0", text: "Warmer Kakao am Ufer.", authorRaw: MemoryAuthor.partner.rawValue, isOwn: false, memoryID: "mem-partner-0"))
            } else if idx % 5 == 0 {
                memories.append(TimelineMemorySnippet(id: "m-own-\(idx)", text: "Quiet lane \(idx).", authorRaw: MemoryAuthor.me.rawValue, isOwn: true, memoryID: "mem-own-\(idx)"))
            } else if idx == 1 {
                memories.append(TimelineMemorySnippet(id: "m-sealed-1", text: "Secret surprise note!", authorRaw: MemoryAuthor.partner.rawValue, isOwn: false, memoryID: "mem-sealed-1", isSealedUntilBothWritten: true))
            }
            items.append(TimelineItemSnapshot(
                id: "p-\(idx)",
                title: "Photo \(idx)",
                date: date,
                kindRaw: (includeVideo && idx == photoCount - 1) ? MediaKind.video.rawValue : MediaKind.photo.rawValue,
                tripID: "trip-kyoto",
                placeHint: "Fallback Place",
                memories: memories,
                dayKey: dayKey
            ))
        }

        let grouped = Dictionary(grouping: items) { $0.dayKey ?? "2025-10-14" }
        let days: [TimelineDay] = grouped.keys.sorted().map { key in
            let dayItems = grouped[key] ?? []
            let place = TimelinePlace(id: "place-\(key)", date: dayItems.first?.date, name: "Kyoto", cityName: "Kyoto", items: dayItems)
            return TimelineDay(id: "day-\(key)", date: dayItems.first?.date, events: [.place(place)], memoryKey: key)
        }
        return TimelineTrip(id: "trip-kyoto", name: "Autumn in Kyoto", days: days, startDate: baseDate)
    }

    func testBuildInputsExtractsCaptionsCountsEndQuoteAndPreviews() {
        let trip = makeTrip(photoCount: 6, includeVideo: true)
        let collectionMemories = [
            ChapterReadCollectionMemory(id: "cm-day", scope: .day, scopeKey: "2025-10-14", text: "Day one notes", isOwn: true),
            ChapterReadCollectionMemory(id: "cm-trip", scope: .trip, scopeKey: "trip-kyoto", text: "First autumn leaves together.", isOwn: true),
        ]
        let focus = CoverFocus(x: 0.4, y: 0.25)

        let built = PhoneChapterSlideshowModel.buildInputs(
            chapter: trip,
            coverID: "p-2",
            coverCandidateIDs: ["p-1", "p-2"],
            collectionMemories: collectionMemories,
            isFavorite: { $0 == "p-1" },
            isPartnerFavorite: { $0 == "p-0" },
            personIDsForPhoto: { $0 == "p-0" ? ["person-me", "person-partner"] : [] },
            ourPersonIDs: ["person-me", "person-partner"],
            stackIDForPhoto: { $0 == "p-3" ? "stack-a" : nil },
            focusForPhoto: { $0 == "p-2" ? focus : nil }
        )

        XCTAssertEqual(built.candidates.count, 6)
        XCTAssertEqual(built.entriesByID["p-0"]?.ownCaption, "Evening breeze by the river.")
        XCTAssertEqual(built.entriesByID["p-0"]?.partnerCaption, "Warmer Kakao am Ufer.")
        XCTAssertEqual(built.entriesByID["p-0"]?.partnerMemoryID, "mem-partner-0")
        XCTAssertNil(built.entriesByID["p-1"]?.partnerCaption, "Sealed blind-box partner memory must stay hidden until own memory is written")
        XCTAssertEqual(built.entriesByID["p-0"]?.placeLabel, "Kyoto")
        XCTAssertEqual(built.entriesByID["p-2"]?.focus, focus)

        let p0 = built.candidates.first { $0.id == "p-0" }
        XCTAssertEqual(p0?.ourPeople, 2)
        XCTAssertEqual(p0?.partnerFavorite, true)
        let p2 = built.candidates.first { $0.id == "p-2" }
        XCTAssertEqual(p2?.isCover, true)
        XCTAssertEqual(p2?.isCoverCandidate, true)
        let p3 = built.candidates.first { $0.id == "p-3" }
        XCTAssertEqual(p3?.stackKey, "stack-a")

        // 2 photo memories on p-0 + 1 on p-5 + 2 collection memories = 5
        XCTAssertEqual(built.memoryCount, 5)
        XCTAssertEqual(built.endQuote, "First autumn leaves together.")
        // Cover first, stills only (p-5 is video), up to 3 previews.
        XCTAssertEqual(built.endPreviewIDs.count, 3)
        XCTAssertEqual(built.endPreviewIDs.first, "p-2")
        XCTAssertFalse(built.endPreviewIDs.contains("p-5"))
    }

    func testHighlightsScopeDefaultsAndPreservesCurrentSlideAcrossScopeSwitch() throws {
        let backend = SpyAudioBackend()
        let player = try makeTestPlayer(backend: backend, cachedTracks: [.lightPiano])
        let trip = makeTrip(photoCount: 36)
        let built = PhoneChapterSlideshowModel.buildInputs(chapter: trip, coverID: "p-0")
        let t0 = Date(timeIntervalSince1970: 1_760_500_000)

        let model = PhoneChapterSlideshowModel(
            chapterID: trip.id,
            chapterTitle: trip.name,
            dateSpan: "Oct 14 – 19",
            dayCount: trip.datedDayCount,
            isTogether: true,
            myName: "Alex",
            partnerName: "Lina",
            candidates: built.candidates,
            entriesByID: built.entriesByID,
            memoryCount: built.memoryCount,
            endQuote: built.endQuote,
            endPreviewIDs: built.endPreviewIDs,
            reduceMotion: false,
            audioPlayer: player,
            now: t0
        )

        XCTAssertEqual(model.scope, .highlights)
        XCTAssertTrue(model.hasMultipleScopes)
        XCTAssertGreaterThanOrEqual(model.highlightsCount, 15)
        XCTAssertLessThanOrEqual(model.highlightsCount, 25)
        XCTAssertEqual(model.allCount, 36)

        model.nextSlide(now: t0.addingTimeInterval(1))
        let keptID = try XCTUnwrap(model.currentSlide?.id)

        model.setScope(.all, now: t0.addingTimeInterval(2))
        XCTAssertEqual(model.scope, .all)
        XCTAssertEqual(model.slides.count, 36)
        XCTAssertEqual(model.currentSlide?.id, keptID)

        model.setScope(.highlights, now: t0.addingTimeInterval(3))
        XCTAssertEqual(model.scope, .highlights)
        XCTAssertEqual(model.currentSlide?.id, keptID)
    }

    func testPlaybackProgressPauseResumeAndBackgroundPause() throws {
        let backend = SpyAudioBackend()
        let player = try makeTestPlayer(backend: backend, cachedTracks: [.lightPiano])
        let trip = makeTrip(photoCount: 3)
        let built = PhoneChapterSlideshowModel.buildInputs(chapter: trip, coverID: "p-0")
        let t0 = Date(timeIntervalSince1970: 1_760_500_000)

        let model = PhoneChapterSlideshowModel(
            chapterID: trip.id,
            chapterTitle: trip.name,
            dateSpan: nil,
            dayCount: 1,
            isTogether: false,
            myName: "Alex",
            partnerName: "Lina",
            candidates: built.candidates,
            entriesByID: built.entriesByID,
            memoryCount: built.memoryCount,
            endQuote: built.endQuote,
            endPreviewIDs: built.endPreviewIDs,
            reduceMotion: false,
            audioPlayer: player,
            now: t0
        )
        model.startAudio()
        let firstDwell = try XCTUnwrap(model.currentSlide?.dwellDuration)
        XCTAssertGreaterThan(firstDwell, 4.5, "dual-caption slide should dwell longer than no-caption slide")

        let mid = t0.addingTimeInterval(firstDwell / 2)
        XCTAssertEqual(model.currentSlideProgress(at: mid), 0.5, accuracy: 0.01)

        model.togglePlayPause(now: mid)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(backend.pauseCount, 1)
        XCTAssertEqual(model.currentSlideProgress(at: mid.addingTimeInterval(10)), 0.5, accuracy: 0.01)

        let resumeTime = mid.addingTimeInterval(10)
        model.togglePlayPause(now: resumeTime)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(backend.resumeCount, 1)
        XCTAssertEqual(model.currentSlideProgress(at: resumeTime), 0.5, accuracy: 0.01)

        model.pauseForBackground(now: resumeTime.addingTimeInterval(0.5))
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.controlsVisible)
        XCTAssertEqual(backend.pauseCount, 2)
    }

    func testAdvanceToEndPagePreviousFromEndAndReplay() throws {
        let backend = SpyAudioBackend()
        let player = try makeTestPlayer(backend: backend, cachedTracks: [.lightPiano])
        let trip = makeTrip(photoCount: 2)
        let built = PhoneChapterSlideshowModel.buildInputs(chapter: trip, coverID: "p-0")
        let t0 = Date(timeIntervalSince1970: 1_760_500_000)

        let model = PhoneChapterSlideshowModel(
            chapterID: trip.id,
            chapterTitle: trip.name,
            dateSpan: nil,
            dayCount: 1,
            isTogether: true,
            myName: "Alex",
            partnerName: "Lina",
            candidates: built.candidates,
            entriesByID: built.entriesByID,
            memoryCount: built.memoryCount,
            endQuote: built.endQuote,
            endPreviewIDs: built.endPreviewIDs,
            reduceMotion: true,
            audioPlayer: player,
            now: t0
        )
        XCTAssertEqual(model.plan.transitionStyle, .crossfadeOnly)
        model.startAudio()

        let d0 = try XCTUnwrap(model.currentSlide?.dwellDuration)
        model.advanceIfElapsed(at: t0.addingTimeInterval(d0 + 0.1))
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertFalse(model.isAtEnd)

        let d1 = try XCTUnwrap(model.currentSlide?.dwellDuration)
        model.advanceIfElapsed(at: t0.addingTimeInterval(d0 + 0.1 + d1 + 0.1))
        XCTAssertTrue(model.isAtEnd)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.overallProgress(at: t0.addingTimeInterval(100)), 1.0, accuracy: 0.001)

        model.previousSlide(now: t0.addingTimeInterval(101))
        XCTAssertFalse(model.isAtEnd)
        XCTAssertEqual(model.currentIndex, 1)

        model.nextSlide(now: t0.addingTimeInterval(102))
        XCTAssertTrue(model.isAtEnd)

        model.replay(now: t0.addingTimeInterval(103))
        XCTAssertFalse(model.isAtEnd)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.currentIndex, 0)
    }

    func testControlsToggleIdleAutoHideAndAudioTrackSelection() throws {
        let backend = SpyAudioBackend()
        let player = try makeTestPlayer(backend: backend, cachedTracks: [.lightPiano, .acousticGuitar])
        let trip = makeTrip(photoCount: 3)
        let built = PhoneChapterSlideshowModel.buildInputs(chapter: trip, coverID: "p-0")
        let model = PhoneChapterSlideshowModel(
            chapterID: trip.id,
            chapterTitle: trip.name,
            dateSpan: nil,
            dayCount: 1,
            isTogether: false,
            myName: "Alex",
            partnerName: "Lina",
            candidates: built.candidates,
            entriesByID: built.entriesByID,
            memoryCount: 0,
            endQuote: nil,
            endPreviewIDs: built.endPreviewIDs,
            reduceMotion: false,
            audioPlayer: player
        )

        XCTAssertTrue(model.controlsVisible)
        XCTAssertTrue(model.canHideControls)
        model.toggleControls()
        XCTAssertFalse(model.controlsVisible)
        model.toggleControls()
        XCTAssertTrue(model.controlsVisible)

        model.hideControlsIfIdle()
        XCTAssertFalse(model.controlsVisible)

        // Pausing prevents auto-hide.
        model.togglePlayPause()
        XCTAssertTrue(model.controlsVisible)
        XCTAssertFalse(model.canHideControls)
        model.hideControlsIfIdle()
        XCTAssertTrue(model.controlsVisible)

        // Music selection and silent fallback for uncached gentleRain when network disabled.
        XCTAssertFalse(model.audioPlayer.isMuted)
        XCTAssertEqual(model.audioPlayer.selectedTrack, .lightPiano)

        model.selectTrack(.acousticGuitar)
        XCTAssertEqual(model.audioPlayer.selectedTrack, .acousticGuitar)
        XCTAssertEqual(model.audioPlayer.state, .playing(.acousticGuitar))

        model.selectTrack(.gentleRain)
        XCTAssertEqual(model.audioPlayer.selectedTrack, .gentleRain)
        XCTAssertEqual(model.audioPlayer.state, .silent)

        model.selectTrack(.none)
        XCTAssertTrue(model.audioPlayer.isMuted)
        XCTAssertEqual(model.audioPlayer.state, .silent)

        model.stopAudio()
        XCTAssertEqual(model.audioPlayer.state, .idle)
    }

    func testFormattedEndSummaryAndQuoteAcrossThreeLocales() {
        let modelShared = PhoneChapterSlideshowModel(
            chapterID: "c1",
            chapterTitle: "京都秋日",
            dateSpan: "10 月 14 日 – 18 日",
            dayCount: 5,
            isTogether: true,
            myName: "阿川",
            partnerName: "Lina",
            candidates: [],
            entriesByID: [:],
            memoryCount: 18,
            endQuote: "下次秋天一定要再来住一周。",
            endPreviewIDs: [],
            reduceMotion: false
        )
        let zhSummary = modelShared.formattedEndSummary(locale: Locale(identifier: "zh-Hans"))
        XCTAssertTrue(zhSummary.contains("5 天"), "Expected Chinese days in \(zhSummary)")
        XCTAssertTrue(zhSummary.contains("18 段两个人的回忆"), "Expected Chinese shared memories in \(zhSummary)")

        let enSummary = modelShared.formattedEndSummary(locale: Locale(identifier: "en"))
        XCTAssertTrue(enSummary.contains("5 days"), "Expected English days in \(enSummary)")
        XCTAssertTrue(enSummary.contains("18 shared memories"), "Expected English shared memories in \(enSummary)")

        let deSummary = modelShared.formattedEndSummary(locale: Locale(identifier: "de"))
        XCTAssertTrue(deSummary.contains("5 Tage"), "Expected German days in \(deSummary)")
        XCTAssertTrue(deSummary.contains("18 gemeinsame Erinnerungen"), "Expected German shared memories in \(deSummary)")

        XCTAssertEqual(PhoneChapterSlideshowModel.formattedQuote("你好", locale: Locale(identifier: "zh-Hans")), "「你好」")
        XCTAssertEqual(PhoneChapterSlideshowModel.formattedQuote("Hallo", locale: Locale(identifier: "de")), "„Hallo“")
        XCTAssertEqual(PhoneChapterSlideshowModel.formattedQuote("Hello", locale: Locale(identifier: "en")), "“Hello”")
    }

    func testReviewCatalogSlideshowStringsResolveInEnZhHansAndDe() throws {
        let appBundle = Bundle.main
        let expected: [(key: String, zh: String, de: String)] = [
            ("Slideshow", "放映", "Diashow"),
            ("End Slideshow", "结束放映", "Beenden"),
            ("Close", "关闭", "Schließen"),
            ("Highlights", "精选", "Highlights"),
            ("All", "全部", "Alle"),
            ("Light Piano", "轻钢琴", "Leises Klavier"),
            ("Acoustic Guitar", "木吉他", "Akustikgitarre"),
            ("Gentle Rain", "窗边细雨", "Sanfter Regen"),
            ("Muted", "已静音", "Stumm"),
            ("Mute (visuals only)", "静音（仅看画面）", "Ton aus (nur Bilder)"),
            ("AirPlay", "AirPlay 投屏", "AirPlay"),
            ("Play Again", "再放一遍", "Nochmal ansehen"),
            ("Back to Chapter", "返回篇章", "Zurück zum Kapitel"),
            ("Tap the screen for pause, mute, and AirPlay", "轻点屏幕呼出暂停、静音与 AirPlay 投屏", "Tippe für Pause, Stumm und AirPlay"),
        ]
        for (lang, pick): (String, ((key: String, zh: String, de: String)) -> String) in [
            ("en", { $0.key }),
            ("zh-Hans", { $0.zh }),
            ("de", { $0.de }),
        ] {
            let lprojPath = try XCTUnwrap(appBundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))
            for item in expected {
                let resolved = L10nTable.review.localized(item.key, bundle: langBundle)
                XCTAssertEqual(resolved, pick(item), "Unexpected \(lang) value for \(item.key)")
            }
        }
    }

    func testSlideshowViewAndCoverButtonConstructInLightAndDarkAppearances() throws {
        let backend = SpyAudioBackend()
        let player = try makeTestPlayer(backend: backend, cachedTracks: [.lightPiano])
        let trip = makeTrip(photoCount: 3)
        let built = PhoneChapterSlideshowModel.buildInputs(chapter: trip, coverID: "p-0")
        let model = PhoneChapterSlideshowModel(
            chapterID: trip.id,
            chapterTitle: trip.name,
            dateSpan: "Oct 14 – 16",
            dayCount: 3,
            isTogether: true,
            myName: "Alex",
            partnerName: "Lina",
            candidates: built.candidates,
            entriesByID: built.entriesByID,
            memoryCount: built.memoryCount,
            endQuote: built.endQuote,
            endPreviewIDs: built.endPreviewIDs,
            reduceMotion: false,
            audioPlayer: player
        )

        for style in [UIUserInterfaceStyle.light, .dark] {
            let host = UIHostingController(rootView: PhoneChapterSlideshowView(model: model, onClose: {}))
            host.overrideUserInterfaceStyle = style
            host.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            host.view.layoutIfNeeded()
            XCTAssertNotNil(host.view)

            let buttonHost = UIHostingController(rootView: PhoneChapterSlideshowButton(isCollapsed: style == .dark, action: {}))
            buttonHost.overrideUserInterfaceStyle = style
            buttonHost.view.layoutIfNeeded()
            XCTAssertNotNil(buttonHost.view)
        }

        // Empty state also constructs cleanly.
        let emptyModel = PhoneChapterSlideshowModel(
            chapterID: "empty",
            chapterTitle: "Empty",
            dateSpan: nil,
            dayCount: 0,
            isTogether: false,
            myName: "",
            partnerName: "",
            candidates: [],
            entriesByID: [:],
            memoryCount: 0,
            endQuote: nil,
            endPreviewIDs: [],
            reduceMotion: false,
            audioPlayer: player
        )
        let emptyHost = UIHostingController(rootView: PhoneChapterSlideshowView(model: emptyModel, onClose: {}))
        emptyHost.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        emptyHost.view.layoutIfNeeded()
        XCTAssertTrue(emptyModel.slides.isEmpty)
        XCTAssertFalse(emptyModel.isPlaying)
    }
}
