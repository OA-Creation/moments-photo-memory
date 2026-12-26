import AppKit
import AVKit
import MomentsCore
import Observation
import SwiftUI

/// Centralized Mac slideshow defaults so display and pacing choices stay easy to adjust in one place.
enum ChapterSlideshowMacPolicy {
    static let controlsIdleSeconds: TimeInterval = 3.0
    static let kenBurnsMaxScale: CGFloat = 1.04
    static let renderWidth = 1600
    static let renderHeight = 1200
    static let endPreviewWidth = 520
    static let endPreviewHeight = 390
    static let minimumWindowSize = NSSize(width: 900, height: 600)

    struct StageLayout: Equatable {
        let topReserve: CGFloat
        let bottomReserve: CGFloat
        let photoWidth: CGFloat
        let photoHeight: CGFloat
        let captionMaxWidth: CGFloat
    }

    static func stageLayout(in size: CGSize, controlsVisible: Bool, hasCaption: Bool) -> StageLayout {
        let topReserve: CGFloat = controlsVisible ? 68 : 20
        let bottomReserve: CGFloat = controlsVisible ? 84 : 20
        let captionReserve: CGFloat = hasCaption ? 104 : 0
        let maxPhotoH = max(180, min(500, size.height - topReserve - bottomReserve - captionReserve - 56))
        let maxPhotoW = max(240, min(720, size.width - 96))
        let photoW = min(maxPhotoW, maxPhotoH * 4.0 / 3.0)
        let photoH = photoW * 3.0 / 4.0
        return StageLayout(
            topReserve: topReserve,
            bottomReserve: bottomReserve,
            photoWidth: photoW,
            photoHeight: photoH,
            captionMaxWidth: max(photoW + 28, 520)
        )
    }
}

/// Unmodified keyboard shortcuts handled by the Mac slideshow window.
enum ChapterSlideshowKeyAction: Equatable {
    case dismiss, togglePlayPause, previousSlide, nextSlide, toggleMute, toggleLightsOut

    static func resolve(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> ChapterSlideshowKeyAction? {
        guard modifierFlags.intersection([.command, .option, .control]).isEmpty else { return nil }
        switch keyCode {
        case 53: return .dismiss
        case 49: return .togglePlayPause
        case 123: return .previousSlide
        case 124: return .nextSlide
        default:
            switch charactersIgnoringModifiers?.lowercased() {
            case "m": return .toggleMute
            case "l": return .toggleLightsOut
            default: return nil
            }
        }
    }
}

/// Toolbar button in Mac chapter detail that opens the instant local slideshow.
struct ChapterSlideshowToolbarButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(String(localized: "Play Slideshow", table: "Review"), systemImage: "play.fill")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderedProminent)
        .tint(Paper.accent)
        .help(String(localized: "Play this chapter’s photos and memories right away", table: "Review"))
        .accessibilityIdentifier("trips.slideshow")
    }
}

/// Resolved per-slide display metadata for Mac playback.
struct MacSlideshowEntry: Identifiable, Equatable, Sendable {
    let id: String
    let date: Date?
    let placeLabel: String?
    let ownCaption: String?
    let partnerCaption: String?
    let partnerMemoryID: String?
    let thumbnailSource: ThumbnailSource?
    var hasMaskedPartnerMemory: Bool = false
    var hasWords: Bool { ownCaption != nil || partnerCaption != nil || hasMaskedPartnerMemory }
}

/// Testable state and playback controller for the Mac chapter slideshow.
@MainActor
@Observable
final class MacChapterSlideshowModel {
    let chapterTitle: String
    let dateSpan: String?
    let dayCount: Int
    let isTogether: Bool
    let myName: String
    let partnerName: String
    let policy: ChapterSlideshowPolicy
    let entriesByID: [String: MacSlideshowEntry]
    let memoryCount: Int
    let endQuote: String?
    let endPreviewIDs: [String]
    let audioPlayer: SlideshowAudioPlayer
    let ownMusic: SlideshowOwnMusic

    private let highlightsPlan: ChapterSlideshowPlan
    private let allPlan: ChapterSlideshowPlan
    private(set) var scope: SlideshowScope
    private(set) var currentIndex = 0
    private(set) var turn = SlideshowTurn()
    private(set) var isPlaying = true
    private(set) var isAtEnd = false
    private(set) var lightsOut: Bool
    private(set) var controlsVisible = true
    private(set) var idleTick = 0
    private(set) var isAirPlayPickerPresented = false
    private(set) var isWindowKey = true
    var isNativeFullScreen = false

    @ObservationIgnored private var slideStartTime: Date
    @ObservationIgnored private var pausedElapsed: TimeInterval = 0
    @ObservationIgnored private var waitsForOwnMusic = false

    var plan: ChapterSlideshowPlan { scope == .highlights ? highlightsPlan : allPlan }
    var highlightsCount: Int { highlightsPlan.slides.count }
    var allCount: Int { allPlan.slides.count }
    var hasMultipleScopes: Bool { allCount > highlightsCount && highlightsCount > 0 }
    var slides: [SlideshowSlide] { plan.slides }
    var currentSlide: SlideshowSlide? { !isAtEnd && slides.indices.contains(currentIndex) ? slides[currentIndex] : nil }
    var currentEntry: MacSlideshowEntry? { currentSlide.flatMap { entriesByID[$0.id] } }
    var nextEntry: MacSlideshowEntry? { slides.indices.contains(currentIndex + 1) ? entriesByID[slides[currentIndex + 1].id] : nil }
    var canHideControls: Bool { isPlaying && !isAtEnd && !slides.isEmpty && !isAirPlayPickerPresented }
    var shouldHideCursor: Bool { !controlsVisible && canHideControls && isWindowKey }
    var glossary: TranslationGlossary { TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName) }

    init(
        chapterTitle: String, dateSpan: String?, dayCount: Int, isTogether: Bool,
        myName: String, partnerName: String, candidates: [SlideshowCandidate],
        entriesByID: [String: MacSlideshowEntry], memoryCount: Int, endQuote: String?,
        endPreviewIDs: [String], reduceMotion: Bool, policy: ChapterSlideshowPolicy = .default,
        audioPlayer: SlideshowAudioPlayer? = nil, now: Date = .now
    ) {
        self.chapterTitle = chapterTitle; self.dateSpan = dateSpan; self.dayCount = dayCount
        self.isTogether = isTogether; self.myName = myName; self.partnerName = partnerName
        self.policy = policy; self.entriesByID = entriesByID; self.memoryCount = memoryCount
        self.endQuote = endQuote; self.endPreviewIDs = endPreviewIDs
        let player: SlideshowAudioPlayer = audioPlayer ?? .live()
        self.audioPlayer = player; self.ownMusic = SlideshowOwnMusic(player: player)
        self.highlightsPlan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights, reduceMotion: reduceMotion, policy: policy)
        self.allPlan = ChapterSlideshowPlan.build(from: candidates, scope: .all, reduceMotion: reduceMotion, policy: policy)
        self.scope = policy.defaultScope
        self.lightsOut = policy.macDefaultLightsOut
        self.slideStartTime = now
        self.isPlaying = !self.highlightsPlan.slides.isEmpty
    }

    static func buildInputs(
        trip: TimelineTrip, coverID: String?, itemByID: [String: MediaItem],
        collectionMemories: [CollectionMemory], shortlistIDs: Set<String>,
        personIDsByPhoto: [String: Set<String>], relations: PersonRelations,
        stackIDForPhoto: (String) -> String?,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> (candidates: [SlideshowCandidate], entriesByID: [String: MacSlideshowEntry], memoryCount: Int, endQuote: String?, endPreviewIDs: [String]) {
        var candidates: [SlideshowCandidate] = []
        var entriesByID: [String: MacSlideshowEntry] = [:]
        var photoMemoryCount = 0
        var firstPhotoQuote: String?

        for snapshot in trip.orderedItems {
            let item = itemByID[snapshot.id]
            let visibleMemories = snapshot.unmaskedMemories(surface: .chapterRead, enabled: ritualsEnabled)
            let ownText = joinedMemoryText(from: visibleMemories.filter(\.isOwn))
            let partnerSnippets = visibleMemories.filter { !$0.isOwn }
            let partnerText = joinedMemoryText(from: partnerSnippets)
            let hasMaskedPartner = ritualsEnabled && snapshot.memories.contains {
                snapshot.isMasked($0, surface: .chapterRead, enabled: true)
            }
            if ownText != nil { photoMemoryCount += 1 }
            if partnerText != nil || hasMaskedPartner { photoMemoryCount += 1 }
            if firstPhotoQuote == nil { firstPhotoQuote = ownText ?? partnerText }

            let isPartnerFavorite = item?.favorites.contains { $0.accountID != MomentsAccount.localID && $0.isFavorite } ?? false
            let personIDs: Set<String> = personIDsByPhoto[snapshot.id] ?? []
            let ourPeople = personIDs.reduce(0) { count, personID in
                let rel = relations.relation(of: personID)
                return (rel == .kind(.me) || rel == .kind(.partner)) ? count + 1 : count
            }
            candidates.append(SlideshowCandidate(
                id: snapshot.id, isVideo: snapshot.kindRaw == MediaKind.video.rawValue,
                isScreenshot: item?.isScreenshot ?? false, isCover: snapshot.id == coverID,
                isCoverCandidate: shortlistIDs.contains(snapshot.id), isFavorite: item?.isFavorite ?? false,
                partnerFavorite: isPartnerFavorite, ownCaption: ownText, partnerCaption: partnerText,
                dayKey: snapshot.dayKey, stackKey: stackIDForPhoto(snapshot.id), ourPeople: ourPeople
            ))
            entriesByID[snapshot.id] = MacSlideshowEntry(
                id: snapshot.id, date: snapshot.date, placeLabel: item?.effectivePlaceName ?? snapshot.placeHint,
                ownCaption: ownText, partnerCaption: partnerText, partnerMemoryID: partnerSnippets.first?.memoryID,
                thumbnailSource: item.map(ThumbnailSource.init(item:)),
                hasMaskedPartnerMemory: hasMaskedPartner
            )
        }

        let trimmedCollection = collectionMemories.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let tripQuote = collectionMemories.first(where: { $0.scope == .trip && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stills = candidates.filter { !$0.isVideo }
        let pool = stills.isEmpty ? candidates : stills
        var previews: [String] = []
        if let coverID, entriesByID[coverID] != nil { previews.append(coverID) }
        for c in pool where previews.count < 3 && !previews.contains(c.id) { previews.append(c.id) }
        return (candidates, entriesByID, photoMemoryCount + trimmedCollection.count, tripQuote ?? trimmedCollection.first ?? firstPhotoQuote, previews)
    }

    private static func joinedMemoryText(from snippets: [TimelineMemorySnippet]) -> String? {
        let lines = snippets.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    func startAudio() { ownMusic.slideshowOpened(); if !slides.isEmpty { audioPlayer.start() } }
    func stopAudio() { audioPlayer.stop() }
    func stop(now: Date = .now) {
        if isPlaying { pausedElapsed = elapsedOnCurrentSlide(at: now) }
        isPlaying = false
        isAirPlayPickerPresented = false
        isNativeFullScreen = false
        controlsVisible = true
        ownMusic.slideshowClosed()
        audioPlayer.stop()
    }
    func noteActivity() { controlsVisible = true; idleTick &+= 1 }
    func hideControlsIfIdle() { if canHideControls { controlsVisible = false } }
    func setAirPlayPickerPresented(_ presented: Bool) {
        guard isAirPlayPickerPresented != presented else { return }
        isAirPlayPickerPresented = presented
        noteActivity()
    }
    func setWindowKey(_ isKey: Bool) {
        isWindowKey = isKey
        if !isKey { controlsVisible = true }
    }
    func selectTrack(_ track: SlideshowTrack) { audioPlayer.selectTrack(track); noteActivity() }
    func selectSong(_ id: String) { audioPlayer.selectSong(id); noteActivity() }
    /// The photos wait while the file window or the list of songs covers them.
    func ownMusicCovers(_ covers: Bool, now: Date = .now) {
        if covers, isPlaying { togglePlayPause(now: now); waitsForOwnMusic = true }
        else if !covers, waitsForOwnMusic { waitsForOwnMusic = false; if !isPlaying, !isAtEnd { togglePlayPause(now: now) } }
    }
    func toggleMute() { audioPlayer.toggleMute(); noteActivity() }
    func toggleLightsOut() { guard policy.macSupportsLightsOutToggle else { return }; lightsOut.toggle(); noteActivity() }
    func elapsedOnCurrentSlide(at now: Date) -> TimeInterval { isPlaying ? max(0, now.timeIntervalSince(slideStartTime)) : pausedElapsed }

    func togglePlayPause(now: Date = .now) {
        guard !slides.isEmpty else { return }
        if isAtEnd { replay(now: now); return }
        if isPlaying {
            pausedElapsed = elapsedOnCurrentSlide(at: now); isPlaying = false; audioPlayer.pause()
        } else {
            slideStartTime = now.addingTimeInterval(-pausedElapsed); isPlaying = true; audioPlayer.resume()
        }
        noteActivity()
    }

    func nextSlide(now: Date = .now) {
        guard !slides.isEmpty else { return }
        turn = leaving(goesBack: false, at: now)
        pausedElapsed = 0; slideStartTime = now
        if currentIndex + 1 < slides.count { isAtEnd = false; currentIndex += 1 }
        else { isAtEnd = true; isPlaying = false; audioPlayer.pause() }
        noteActivity()
    }

    func previousSlide(now: Date = .now) {
        guard !slides.isEmpty else { return }
        guard isAtEnd || currentIndex > 0 else { return }
        turn = leaving(goesBack: true, at: now)
        pausedElapsed = 0; slideStartTime = now
        if isAtEnd {
            isAtEnd = false; currentIndex = max(0, slides.count - 1)
            if isPlaying { audioPlayer.resume() }
        } else { currentIndex = max(0, currentIndex - 1) }
        noteActivity()
    }

    func setScope(_ newScope: SlideshowScope, now: Date = .now) {
        guard scope != newScope else { return }
        let currentID = currentSlide?.id
        turn = leaving(goesBack: false, at: now)
        scope = newScope; pausedElapsed = 0; slideStartTime = now; isAtEnd = false
        currentIndex = currentID.flatMap { id in slides.firstIndex { $0.id == id } } ?? 0
        noteActivity()
    }

    func replay(now: Date = .now) {
        guard !slides.isEmpty else { return }
        isAtEnd = false; currentIndex = 0; pausedElapsed = 0; slideStartTime = now
        isPlaying = true; audioPlayer.start(); noteActivity()
    }

    func currentSlideProgress(at now: Date) -> Double {
        guard let slide = currentSlide, slide.dwellDuration > 0 else { return 0 }
        return min(1, max(0, elapsedOnCurrentSlide(at: now) / slide.dwellDuration))
    }

    func overallProgress(at now: Date) -> Double {
        guard !slides.isEmpty else { return 0 }
        return isAtEnd ? 1 : min(1, max(0, (Double(currentIndex) + currentSlideProgress(at: now)) / Double(slides.count)))
    }

    func advanceIfElapsed(at now: Date) {
        guard isPlaying, !isAtEnd, let slide = currentSlide else { return }
        if elapsedOnCurrentSlide(at: now) + 0.001 > slide.dwellDuration { nextSlide(now: now) }
    }

    /// The turn away from the current photo, which keeps what it shows.
    private func leaving(goesBack: Bool, at now: Date) -> SlideshowTurn {
        SlideshowTurn(goesBack: goesBack, leftAt: currentSlideProgress(at: now), leftNumber: currentIndex + 1, leftCount: slides.count)
    }

    func formattedEndSummary(locale: Locale) -> String {
        var parts: [String] = []
        if let span = dateSpan, !span.isEmpty { parts.append(span) }
        if dayCount > 0 { parts.append(String(localized: LocalizedStringResource("\(dayCount) days", table: "Review", locale: locale))) }
        if memoryCount > 0 {
            let res: LocalizedStringResource = isTogether
                ? LocalizedStringResource("\(memoryCount) shared memories", table: "Review", locale: locale)
                : LocalizedStringResource("\(memoryCount) memories", table: "Review", locale: locale)
            parts.append(String(localized: res))
        }
        return parts.joined(separator: " · ")
    }
}

private struct SlideshowPalette {
    let lightsOut: Bool
    var canvas: Color { lightsOut ? Paper.Night.canvas : Paper.canvas }
    var raised: Color { lightsOut ? Paper.Night.raised : Paper.raised }
    var well: Color { lightsOut ? Paper.Night.well : Paper.well }
    var ink: Color { lightsOut ? Paper.Night.ink : Paper.ink }
    var muted: Color { lightsOut ? Paper.Night.muted : Paper.muted }
    var accent: Color { lightsOut ? Paper.Night.accent : Paper.accent }
    var partner: Color { lightsOut ? Paper.Night.partner : Paper.partner }
    var printPaper: Color { lightsOut ? Paper.Night.printPaper : Paper.printPaper }
    var positive: Color { lightsOut ? Paper.Night.positive : Paper.positive }
    var shadowOpacity: Double { lightsOut ? 0.36 : 0.12 }
}

// MARK: - Main View

struct MacChapterSlideshowView: View {
    @Bindable var model: MacChapterSlideshowModel
    let onClose: () -> Void
    var onCursorHiddenChanged: (Bool) -> Void = { NSCursor.setHiddenUntilMouseMoves($0) }
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var motionReduced: Bool {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-MomentsUITestReduceMotion") { return true }
        if arguments.contains("-MomentsUITestForceMotion") { return false }
        #endif
        return reduceMotion
    }
    private var palette: SlideshowPalette { SlideshowPalette(lightsOut: model.lightsOut) }

    var body: some View {
        ZStack {
            palette.canvas.ignoresSafeArea()
            if model.slides.isEmpty {
                PaperEmptyState(
                    symbol: "photo.on.rectangle.angled",
                    title: String(localized: "No photos to play", table: "Review"),
                    message: String(localized: "Add a few photos to this chapter to start a slideshow.", table: "Review")
                ) { Button(String(localized: "Back to Chapter", table: "Review"), action: onClose).buttonStyle(.borderedProminent) }
            } else if model.isAtEnd {
                endPage.transition(.opacity)
            } else {
                playbackStage.transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if !model.slides.isEmpty {
                topBar.opacity(model.controlsVisible || model.isAtEnd ? 1 : 0).allowsHitTesting(model.controlsVisible || model.isAtEnd)
                    .animation(Motion.animation(model.controlsVisible ? Motion.fadeIn : Motion.fadeOut, reduceMotion: reduceMotion), value: model.controlsVisible)
            }
        }
        .overlay(alignment: .bottom) {
            if !model.slides.isEmpty && !model.isAtEnd {
                bottomControls.padding(.bottom, 24).opacity(model.controlsVisible ? 1 : 0).allowsHitTesting(model.controlsVisible)
                    .animation(Motion.animation(model.controlsVisible ? Motion.fadeIn : Motion.fadeOut, reduceMotion: reduceMotion), value: model.controlsVisible)
            }
        }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: model.lightsOut)
        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: model.isAtEnd)
        .tint(palette.accent)
        .frame(minWidth: ChapterSlideshowMacPolicy.minimumWindowSize.width, minHeight: ChapterSlideshowMacPolicy.minimumWindowSize.height)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.root")
        .sheet(isPresented: Binding(get: { model.ownMusic.isManaging }, set: { model.ownMusic.isManaging = $0 })) { MacSlideshowSongsSheet(music: model.ownMusic) }
        .slideshowMusicImport(model.ownMusic, inList: false)
        .onChange(of: model.ownMusic.coversPhotos) { _, covers in model.ownMusicCovers(covers) }
        .onAppear { model.startAudio(); model.noteActivity() }
        .onDisappear { onCursorHiddenChanged(false); model.stop() }
        .onChange(of: model.shouldHideCursor) { _, hide in onCursorHiddenChanged(hide) }
        .task(id: "\(model.isPlaying)-\(model.currentIndex)-\(model.isAtEnd)-\(model.scope.rawValue)") {
            guard model.isPlaying, !model.isAtEnd, let slide = model.currentSlide else { return }
            try? await Task.sleep(for: .seconds(max(0.05, slide.dwellDuration - model.elapsedOnCurrentSlide(at: .now))))
            if !Task.isCancelled { model.advanceIfElapsed(at: .now) }
        }
        .task(id: "\(model.idleTick)-\(model.canHideControls)") {
            guard model.canHideControls else { return }
            try? await Task.sleep(for: .seconds(ChapterSlideshowMacPolicy.controlsIdleSeconds))
            if !Task.isCancelled { model.hideControlsIfIdle() }
        }
    }

    private func pillButton(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.callout.weight(.medium)).foregroundStyle(palette.ink)
                .padding(.horizontal, 12).padding(.vertical, 6).background(palette.raised, in: Capsule())
                .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(palette.shadowOpacity), radius: 6, y: 2)
        }
        .buttonStyle(.plain).accessibilityIdentifier(id)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            if !model.isNativeFullScreen { Color.clear.frame(width: 64, height: 1) }
            if !model.isAtEnd { pillButton(String(localized: "End Slideshow", table: "Review"), symbol: "xmark", id: "slideshow.close", action: onClose) }
            Spacer(minLength: 12)
            if !model.isAtEnd {
                VStack(spacing: 2) {
                    Text(model.dateSpan.flatMap { $0.isEmpty ? nil : "\(model.chapterTitle) · \($0)" } ?? model.chapterTitle)
                        .font(PaperType.heading).foregroundStyle(palette.ink).lineLimit(1)
                    Text("Paced to memories · instant local playback", tableName: "Review").font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("slideshow.header")
            }
            Spacer(minLength: 12)
            if model.policy.macSupportsLightsOutToggle {
                pillButton(
                    model.lightsOut ? String(localized: "Lights On", table: "Review") : String(localized: "Lights Off", table: "Review"),
                    symbol: model.lightsOut ? "sun.max.fill" : "moon.fill", id: "slideshow.lightsOut"
                ) { model.toggleLightsOut() }
                    .help(String(localized: "Switch between warm paper and a dimmed room backdrop", table: "Review"))
                    .accessibilityValue(model.lightsOut ? "on" : "off")
            }
            if model.isAtEnd {
                pillButton(String(localized: "Close", table: "Review"), symbol: "xmark", id: "slideshow.close", action: onClose)
            } else {
                Text(scopeLabel(for: model.scope, count: model.slides.count))
                    .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(palette.positive)
                    .padding(.horizontal, 12).padding(.vertical, 6).background(palette.positive.opacity(0.14), in: Capsule())
                    .accessibilityIdentifier("slideshow.scopeBadge")
            }
        }
        .padding(.horizontal, 24).padding(.top, 16)
    }

    private var playbackStage: some View {
        GeometryReader { geo in
            let entry = model.currentEntry
            let hasCaption = entry?.hasWords == true
            let layout = stageLayout(for: entry, in: geo.size)
            let slideAnimation = Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)
            let chromeAnimation = Motion.animation(model.controlsVisible ? Motion.fadeIn : Motion.fadeOut, reduceMotion: reduceMotion)

            VStack(spacing: 0) {
                Color.clear.frame(height: layout.topReserve)
                Spacer(minLength: 0)
                if let entry {
                    SlideshowPileView(
                        shownID: entry.id, turn: model.turn, stageWidth: geo.size.width, reduceMotion: motionReduced,
                        width: { stageLayout(for: model.entriesByID[$0], in: geo.size).photoWidth + 28 }
                    ) { id, held in
                        if let printed = model.entriesByID[id] {
                            let own = stageLayout(for: printed, in: geo.size)
                            printFrame(entry: printed, width: own.photoWidth, height: own.photoHeight, held: held)
                        }
                    }

                    ZStack {
                        if hasCaption {
                            captionCard(entry: entry, maxWidth: layout.captionMaxWidth)
                                .padding(.top, 16)
                                .id("caption-\(entry.id)")
                                .transition(.opacity)
                        }
                    }
                    .animation(slideAnimation, value: entry.id)
                }
                Spacer(minLength: 0)
                Color.clear.frame(height: layout.bottomReserve)
            }
            .animation(Motion.animation(Motion.move, reduceMotion: motionReduced), value: entry?.id)
            .animation(chromeAnimation, value: model.controlsVisible)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { model.noteActivity() }
            .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.stage")
        }
    }

    private func stageLayout(for entry: MacSlideshowEntry?, in size: CGSize) -> ChapterSlideshowMacPolicy.StageLayout {
        ChapterSlideshowMacPolicy.stageLayout(in: size, controlsVisible: model.controlsVisible, hasCaption: entry?.hasWords == true)
    }

    private func printFrame(entry: MacSlideshowEntry, width: CGFloat, height: CGFloat, held: SlideshowTurn?) -> some View {
        let usesKenBurns = model.plan.transitionStyle == .kenBurnsCrossfade && !motionReduced
        return VStack(spacing: 10) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !model.isPlaying || !usesKenBurns || held != nil)) { ctx in
                let zoomed: Double = held?.leftAt ?? model.currentSlideProgress(at: ctx.date)
                let scale: CGFloat = usesKenBurns ? 1.0 + (ChapterSlideshowMacPolicy.kenBurnsMaxScale - 1.0) * CGFloat(zoomed) : 1.0
                SlideshowPhotoView(entry: entry, prefetchEntry: model.nextEntry, placeholderColor: palette.well).scaleEffect(scale)
            }
            .frame(width: width, height: height).clipShape(.rect(cornerRadius: PaperRadius.photo))
            HStack(spacing: 12) {
                Text(slideFooterMeta(entry)).font(.caption).foregroundStyle(Paper.muted).lineLimit(1)
                Spacer(minLength: 8)
                Text("\(held?.leftNumber ?? model.currentIndex + 1) / \(held?.leftCount ?? model.slides.count)").font(.caption).monospacedDigit().foregroundStyle(Paper.muted).accessibilityIdentifier("slideshow.counter")
            }
            .frame(width: width)
        }
        .padding(14).background(palette.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(model.lightsOut ? 0.45 : 0.14), radius: 18, y: 8)
    }

    private func captionCard(entry: MacSlideshowEntry, maxWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let own = entry.ownCaption {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(palette.accent).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(AuthorNames.label(isOwn: true, myName: model.myName, partnerName: model.partnerName)).font(.callout.weight(.semibold)).foregroundStyle(palette.accent)
                    Text(own).font(PaperType.memory).foregroundStyle(palette.ink).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("slideshow.caption.own")
            }
            if let partner = entry.partnerCaption {
                HStack(alignment: .top, spacing: 8) {
                    Circle().fill(palette.partner).frame(width: 7, height: 7).padding(.top, 6).accessibilityHidden(true)
                    Text(AuthorNames.label(isOwn: false, myName: model.myName, partnerName: model.partnerName)).font(.callout.weight(.semibold)).foregroundStyle(palette.partner).padding(.top, 1)
                    TranslatedTextBlock(
                        itemID: entry.partnerMemoryID ?? "slideshow-\(entry.id)", text: partner, author: .partner,
                        glossary: model.glossary, presentation: .expanded, font: PaperType.memory,
                        foregroundStyle: palette.ink, footnoteMutedStyle: palette.muted, footnoteAccentStyle: palette.accent,
                        accessibilityIDPrefix: "slideshow.caption.partner"
                    )
                }
            } else if entry.hasMaskedPartnerMemory {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "envelope")
                        .font(.caption)
                        .foregroundStyle(palette.partner)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                    Text(AuthorNames.label(isOwn: false, myName: model.myName, partnerName: model.partnerName))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.partner)
                    Text(BlindBoxVisibility.sealedPartnerPlaceholder)
                        .font(.callout)
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("slideshow.caption.partner.masked")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: maxWidth, alignment: .leading)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(palette.shadowOpacity), radius: 10, y: 3)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.captions")
    }

    private var bottomControls: some View {
        let playLabel = model.isPlaying ? String(localized: "Pause", table: "Review") : String(localized: "Play", table: "Review")
        return HStack(spacing: 12) {
            navButton("chevron.left", label: String(localized: "Previous photo", table: "Review"), id: "slideshow.previous", disabled: model.currentIndex == 0 && !model.isAtEnd) { model.previousSlide() }
            Button { model.togglePlayPause() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.callout.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 34, height: 34).background(palette.accent, in: Circle())
            }
            .buttonStyle(.plain).help(playLabel).accessibilityLabel(playLabel).accessibilityIdentifier("slideshow.playPause")
            navButton("chevron.right", label: String(localized: "Next photo", table: "Review"), id: "slideshow.next", disabled: false) { model.nextSlide() }

            TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !model.isPlaying)) { ctx in
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.well)
                        Capsule().fill(palette.accent).frame(width: max(4, proxy.size.width * model.overallProgress(at: ctx.date)))
                    }
                }
                .frame(width: 120, height: 5)
            }
            .accessibilityIdentifier("slideshow.progress")

            if model.hasMultipleScopes {
                TrailingMenuButton(identifier: "slideshow.scope", help: String(localized: "Slideshow selection", table: "Review"), style: .plain) {
                    TrailingMenuItem.action(title: scopeLabel(for: .highlights, count: model.highlightsCount), isSelected: model.scope == .highlights, identifier: "slideshow.scope.highlights") { model.setScope(.highlights) }
                    TrailingMenuItem.action(title: scopeLabel(for: .all, count: model.allCount), isSelected: model.scope == .all, identifier: "slideshow.scope.all") { model.setScope(.all) }
                } label: {
                    HStack(spacing: 4) { Text(scopeLabel(for: model.scope, count: model.slides.count)); Image(systemName: "chevron.down").font(.caption) }
                        .font(.callout).monospacedDigit().foregroundStyle(palette.ink)
                        .padding(.horizontal, 10).padding(.vertical, 5).background(palette.well, in: Capsule())
                }
            }

            TrailingMenuButton(identifier: "slideshow.music", help: String(localized: "Background Music", table: "Review"), style: .plain) {
                TrailingMenuItem.sectionHeader(String(localized: "Background Music", table: "Review"))
                SlideshowTrack.musicTracks.map { track in
                    TrailingMenuItem.action(title: trackTitle(track), isSelected: !model.audioPlayer.isMuted && model.audioPlayer.selectedTrack == track, systemImage: "music.note", identifier: "slideshow.music.\(track.rawValue)") { model.selectTrack(track) }
                }
                if !model.ownMusic.songs.isEmpty {
                    TrailingMenuItem.divider
                    TrailingMenuItem.sectionHeader(String(localized: "My Music", table: "Review"))
                    model.ownMusic.songs.map { song in
                        TrailingMenuItem.action(title: song.title, isSelected: !model.audioPlayer.isMuted && model.audioPlayer.selected == .song(id: song.id), systemImage: "music.note", identifier: "slideshow.music.song.\(song.id)") { model.selectSong(song.id) }
                    }
                }
                TrailingMenuItem.divider
                TrailingMenuItem.action(title: String(localized: "Import Music…", table: "Review"), isEnabled: !model.ownMusic.isImporting, systemImage: "plus", identifier: "slideshow.music.import") { model.ownMusic.startImport() }
                if !model.ownMusic.songs.isEmpty {
                    TrailingMenuItem.action(title: String(localized: "Manage My Music…", table: "Review"), systemImage: "music.note.list", identifier: "slideshow.music.manage") { model.ownMusic.isManaging = true }
                }
                TrailingMenuItem.divider
                TrailingMenuItem.action(title: String(localized: "Mute (visuals only)", table: "Review"), isSelected: model.audioPlayer.isMuted, systemImage: "speaker.slash", identifier: "slideshow.music.mute") { model.selectTrack(.none) }
            } label: {
                HStack(spacing: 4) {
                    if model.ownMusic.isImporting { SlideshowImportSpinner() } else { Image(systemName: model.audioPlayer.isMuted ? "speaker.slash" : "music.note").inlineIcon() }
                    SlideshowSongTitleWidth(limit: 150) { Text(currentMusicTitle).lineLimit(1) }
                }
                .font(.callout).foregroundStyle(palette.ink).padding(.horizontal, 10).padding(.vertical, 5).background(palette.well, in: Capsule())
            }

            HStack(spacing: 4) {
                AirPlayRoutePickerRepresentable(tintColor: NSColor(palette.accent)) { presented in
                    model.setAirPlayPickerPresented(presented)
                }
                .frame(width: 20, height: 20)
                Text("AirPlay", tableName: "Review").font(.callout.weight(.medium)).foregroundStyle(palette.accent)
            }
            .padding(.horizontal, 10).padding(.vertical, 4).background(palette.accent.opacity(0.14), in: Capsule())
            .help(String(localized: "Stream to Apple TV or AirPlay display", table: "Review"))
            .accessibilityIdentifier("slideshow.airplay")
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(palette.raised, in: Capsule())
        .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(model.lightsOut ? 0.44 : 0.16), radius: 14, y: 6)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.controls")
    }

    private func navButton(_ symbol: String, label: String, id: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.semibold)).foregroundStyle(palette.ink).frame(width: 28, height: 28).contentShape(Circle())
        }
        .buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.38 : 1).help(label).accessibilityLabel(label).accessibilityIdentifier(id)
    }

    private var endPage: some View {
        let summary = model.formattedEndSummary(locale: locale)
        return VStack(spacing: 20) {
            endFannedStack
            VStack(spacing: 8) {
                Text(model.chapterTitle).font(PaperType.hero).foregroundStyle(palette.ink).multilineTextAlignment(.center)
                if !summary.isEmpty { Text(summary).font(.callout).foregroundStyle(palette.muted).multilineTextAlignment(.center) }
            }
            if let quote = model.endQuote {
                Text(verbatim: formattedQuote(quote)).font(PaperType.memory).foregroundStyle(palette.ink).multilineTextAlignment(.center)
                    .padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: 520)
                    .background(palette.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                    .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(palette.shadowOpacity), radius: 8, y: 2)
                    .accessibilityIdentifier("slideshow.end.quote")
            }
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Text("Back to Chapter", tableName: "Review").font(.body.weight(.medium)).foregroundStyle(palette.ink)
                        .padding(.horizontal, 16).padding(.vertical, 8).background(palette.raised, in: Capsule())
                        .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(palette.shadowOpacity), radius: 6, y: 2)
                }
                .buttonStyle(.plain).accessibilityIdentifier("slideshow.end.back")
                Button { model.replay() } label: {
                    Label(String(localized: "Play Again", table: "Review"), systemImage: "arrow.counterclockwise")
                        .font(.body.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 8).background(palette.accent, in: Capsule())
                }
                .buttonStyle(.plain).accessibilityIdentifier("slideshow.end.replay")
            }
            .padding(.top, 4)
        }
        .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.end")
    }

    private var endFannedStack: some View {
        let ids = model.endPreviewIDs
        return ZStack {
            if ids.count > 1, let left = model.entriesByID[ids[1]] { endPrintCard(entry: left).rotationEffect(.degrees(reduceMotion ? 0 : -7)).offset(x: reduceMotion ? 0 : -28, y: 4) }
            if ids.count > 2, let right = model.entriesByID[ids[2]] { endPrintCard(entry: right).rotationEffect(.degrees(reduceMotion ? 0 : 7)).offset(x: reduceMotion ? 0 : 28, y: 4) }
            if let front = ids.first.flatMap({ model.entriesByID[$0] }) { endPrintCard(entry: front) }
        }
        .frame(height: 170)
    }

    private func endPrintCard(entry: MacSlideshowEntry) -> some View {
        SlideshowPhotoView(entry: entry, prefetchEntry: nil, placeholderColor: palette.well, targetWidth: ChapterSlideshowMacPolicy.endPreviewWidth, targetHeight: ChapterSlideshowMacPolicy.endPreviewHeight)
            .frame(width: 196, height: 147).clipShape(.rect(cornerRadius: PaperRadius.photo))
            .padding(6).background(palette.printPaper, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
            .shadow(color: (model.lightsOut ? Paper.Night.shadow : Paper.shadow).opacity(model.lightsOut ? 0.42 : 0.14), radius: 10, y: 4)
    }

    private func slideFooterMeta(_ entry: MacSlideshowEntry) -> String {
        let dateText = entry.date.map { $0.formatted(Date.FormatStyle(locale: locale).month(.abbreviated).day()) }
        let placeText = entry.placeLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [dateText, placeText?.isEmpty == false ? placeText : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func formattedQuote(_ quote: String) -> String {
        let code = locale.language.languageCode?.identifier ?? ""
        return code.hasPrefix("zh") ? "「\(quote)」" : (code.hasPrefix("de") ? "„\(quote)“" : "“\(quote)”")
    }

    private func scopeLabel(for scope: SlideshowScope, count: Int) -> String {
        scope == .highlights
            ? String(localized: LocalizedStringResource("Highlights (\(count))", table: "Review", locale: locale))
            : String(localized: LocalizedStringResource("All (\(count))", table: "Review", locale: locale))
    }

    private var currentMusicTitle: String {
        if model.ownMusic.isImporting { return String(localized: "Importing…", table: "Review") }
        if model.audioPlayer.isMuted || model.audioPlayer.selected.isSilent { return String(localized: "Muted", table: "Review") }
        return model.audioPlayer.selectedSong?.title ?? trackTitle(model.audioPlayer.selectedTrack ?? SlideshowTrack.none)
    }

    private func trackTitle(_ track: SlideshowTrack) -> String {
        switch track {
        case .lightPiano: return String(localized: "Light Piano", table: "Review")
        case .acousticGuitar: return String(localized: "Acoustic Guitar", table: "Review")
        case .gentleRain: return String(localized: "Gentle Rain", table: "Review")
        case .none: return String(localized: "Muted", table: "Review")
        }
    }
}

// MARK: - Async Photo Loader, AirPlay & Presenter Hook

private struct SlideshowPhotoView: View {
    let entry: MacSlideshowEntry
    let prefetchEntry: MacSlideshowEntry?
    let placeholderColor: Color
    var targetWidth: Int = ChapterSlideshowMacPolicy.renderWidth
    var targetHeight: Int = ChapterSlideshowMacPolicy.renderHeight
    @State private var loadedImage: ThumbnailImage?

    var body: some View {
        ZStack {
            placeholderColor
            if let image = loadedImage ?? ThumbnailCache.shared.bestCachedImage(for: entry.id) { Image(nsImage: image).resizable().scaledToFill() }
        }
        .clipped()
        .task(id: "\(entry.id)-\(targetWidth)x\(targetHeight)") {
            guard let source = entry.thumbnailSource else { return }
            if let full = await ThumbnailCache.shared.image(for: source, width: targetWidth, height: targetHeight, allowNetworkAccess: true), !Task.isCancelled { loadedImage = full }
            if let nextSource = prefetchEntry?.thumbnailSource, !Task.isCancelled { _ = await ThumbnailCache.shared.image(for: nextSource, width: targetWidth, height: targetHeight, allowNetworkAccess: true) }
        }
    }
}

private struct AirPlayRoutePickerRepresentable: NSViewRepresentable {
    let tintColor: NSColor
    let onPickerPresentedChanged: @MainActor (Bool) -> Void

    @MainActor
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onPickerPresentedChanged: @MainActor (Bool) -> Void
        init(onPickerPresentedChanged: @MainActor @escaping (Bool) -> Void) {
            self.onPickerPresentedChanged = onPickerPresentedChanged
        }
        nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor [weak self] in self?.onPickerPresentedChanged(true) }
        }
        nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor [weak self] in self?.onPickerPresentedChanged(false) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onPickerPresentedChanged: onPickerPresentedChanged) }

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.isRoutePickerButtonBordered = false
        picker.delegate = context.coordinator
        picker.setRoutePickerButtonColor(tintColor, for: .normal)
        picker.setRoutePickerButtonColor(tintColor, for: .active)
        return picker
    }
    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        context.coordinator.onPickerPresentedChanged = onPickerPresentedChanged
        nsView.setRoutePickerButtonColor(tintColor, for: .normal)
        nsView.setRoutePickerButtonColor(tintColor, for: .active)
    }
    static func dismantleNSView(_ nsView: AVRoutePickerView, coordinator: Coordinator) {
        nsView.delegate = nil
        nsView.player = nil
    }
}

struct ChapterSlideshowHost: ViewModifier {
    @Binding var isPresented: Bool
    let trip: TimelineTrip
    let title: String
    let dateSpan: String?
    let coverID: String?
    let itemByID: [String: MediaItem]
    let collectionMemories: [CollectionMemory]
    let isTogether: Bool
    let myName: String
    let partnerName: String

    @Environment(LibraryStore.self) private var store
    @Environment(PhotoStackModel.self) private var stacks: PhotoStackModel?
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.translationCoordinator) private var translationCoordinator
    @Environment(\.openTranslationAISettings) private var openTranslationAISettings
    @State private var controller = ChapterSlideshowWindowController()

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { _, show in show ? presentWindow() : controller.dismiss() }
            .onChange(of: trip.id) { _, _ in if isPresented { isPresented = false }; controller.dismiss() }
            .onDisappear { if isPresented { isPresented = false }; controller.dismiss() }
    }

    private func presentWindow() {
        let built = MacChapterSlideshowModel.buildInputs(
            trip: trip, coverID: coverID, itemByID: itemByID, collectionMemories: collectionMemories,
            shortlistIDs: Set(ChapterCoverStore.shortlist(for: trip.id)), personIDsByPhoto: store.personIDsByPhoto(),
            relations: PeopleRelationStore.relations(), stackIDForPhoto: { stacks?.stack(containing: $0)?.id }
        )
        let resolvedTitle = PrivateChapterNamePolicy.displayTitle(
            tripID: trip.id, realTitle: title, sharing: SharingController.current
        )
        let model = MacChapterSlideshowModel(
            chapterTitle: resolvedTitle, dateSpan: dateSpan, dayCount: trip.datedDayCount, isTogether: isTogether,
            myName: myName, partnerName: partnerName, candidates: built.candidates, entriesByID: built.entriesByID,
            memoryCount: built.memoryCount, endQuote: built.endQuote, endPreviewIDs: built.endPreviewIDs, reduceMotion: reduceMotion
        )
        let presented = $isPresented
        controller.present(model: model, hostWindow: NSApp.keyWindow ?? NSApp.mainWindow, locale: locale, translationCoordinator: translationCoordinator, openTranslationAISettings: openTranslationAISettings) {
            if presented.wrappedValue { presented.wrappedValue = false }
        }
    }
}

@MainActor
private final class ChapterSlideshowWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var hostWindow: NSWindow?
    private var model: MacChapterSlideshowModel?
    private var onDismissed: (() -> Void)?
    private var eventMonitor: Any?

    func present(
        model: MacChapterSlideshowModel, hostWindow: NSWindow?, locale: Locale,
        translationCoordinator: TranslationCoordinator?, openTranslationAISettings: (@MainActor () -> Void)?,
        onDismissed: @escaping () -> Void
    ) {
        dismiss()
        self.model = model; self.hostWindow = hostWindow; self.onDismissed = onDismissed
        let minSize = ChapterSlideshowMacPolicy.minimumWindowSize
        let frame = hostWindow.map { NSRect(x: $0.frame.origin.x, y: $0.frame.origin.y, width: max(minSize.width, $0.frame.width), height: max(minSize.height, $0.frame.height)) }
            ?? NSRect(x: 120, y: 120, width: 1120, height: 740)

        let panel = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = model.chapterTitle; panel.titleVisibility = .hidden; panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false; panel.acceptsMouseMovedEvents = true; panel.minSize = minSize; panel.collectionBehavior = [.fullScreenPrimary]
        panel.identifier = NSUserInterfaceItemIdentifier("slideshow.window"); panel.delegate = self

        let root = MacChapterSlideshowView(model: model) { [weak self] in self?.dismiss() }
            .environment(\.locale, locale).environment(\.translationCoordinator, translationCoordinator).environment(\.openTranslationAISettings, openTranslationAISettings)
        panel.contentViewController = NSHostingController(rootView: root)
        panel.setFrame(frame, display: true); panel.makeKeyAndOrderFront(nil)
        self.window = panel

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let target = self.window, event.window === target else { return event }
                if event.type == .mouseMoved { self.model?.noteActivity(); return event }
                return self.handleKey(event) ? nil : event
            }
        }
    }

    func dismiss() {
        let active = window; window = nil
        let inFullScreen = active?.styleMask.contains(.fullScreen) == true
        active?.delegate = nil
        active?.contentViewController = nil
        if !inFullScreen { active?.orderOut(nil) }
        active?.close()
        finishDismiss()
    }

    func windowWillClose(_ notification: Notification) {
        (notification.object as? NSWindow)?.contentViewController = nil
        window = nil
        finishDismiss()
    }
    func windowDidBecomeKey(_ notification: Notification) { model?.setWindowKey(true) }
    func windowDidResignKey(_ notification: Notification) { model?.setWindowKey(false); NSCursor.setHiddenUntilMouseMoves(false) }
    func windowDidEnterFullScreen(_ notification: Notification) { model?.isNativeFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { model?.isNativeFullScreen = false }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard let model,
              let action = ChapterSlideshowKeyAction.resolve(
                keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifierFlags: event.modifierFlags
              ) else { return false }
        switch action {
        case .dismiss: dismiss()
        case .togglePlayPause: model.togglePlayPause()
        case .previousSlide: model.previousSlide()
        case .nextSlide: model.nextSlide()
        case .toggleMute: model.toggleMute()
        case .toggleLightsOut: model.toggleLightsOut()
        }
        return true
    }

    private func finishDismiss() {
        NSCursor.setHiddenUntilMouseMoves(false)
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil; model?.stop(); model = nil
        hostWindow?.makeKeyAndOrderFront(nil); hostWindow = nil
        let callback = onDismissed; onDismissed = nil; callback?()
    }
}
