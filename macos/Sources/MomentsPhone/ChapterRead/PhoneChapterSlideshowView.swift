import AVKit
import MomentsCore
import Observation
import SwiftUI
import UIKit

/// Centralized iPhone slideshow constants so pacing and display defaults stay in one place.
enum PhoneChapterSlideshowPolicy {
    static let controlsIdleSeconds: TimeInterval = 3.0
    static let kenBurnsMaxScale: CGFloat = 1.04
    static let renderWidth = 1400
    static let renderHeight = 1050
    static let endPreviewWidth = 520
    static let endPreviewHeight = 390
    static let swipeThreshold: CGFloat = 44
}

/// Ensures tapping "Open AI Settings" inside the slideshow full-screen cover
/// finishes dismissing the cover before presenting Settings on `PhoneRootView`.
struct PhoneSlideshowSettingsHandoff {
    private(set) var pending = false
    mutating func requestOpen(dismiss: () -> Void) { pending = true; dismiss() }
    mutating func consumeOnDismiss(openSettings: () -> Void) {
        guard pending else { return }; pending = false; openSettings()
    }
}

/// Top-right cover glass button that launches the instant local chapter slideshow.
struct PhoneChapterSlideshowButton: View {
    let isCollapsed: Bool
    /// Drops the word where the bar has no room for it.
    var iconOnly: Bool = false
    let action: () -> Void
    var body: some View {
        PhoneGlassButton(
            String(localized: "Slideshow", table: "Review"),
            symbol: "play.fill",
            glass: isCollapsed ? .regular : .prominent,
            iconOnly: isCollapsed || iconOnly,
            action: action
        )
        .accessibilityIdentifier("chapter.slideshow")
    }
}

/// Resolved per-slide display metadata for iPhone portrait playback.
struct PhoneSlideshowEntry: Identifiable, Equatable, Sendable {
    let id: String
    let date: Date?
    let placeLabel: String?
    let ownCaption: String?
    let partnerCaption: String?
    let partnerMemoryID: String?
    let focus: CoverFocus?
    var hasMaskedPartnerMemory: Bool = false
    var hasWords: Bool { ownCaption != nil || partnerCaption != nil || hasMaskedPartnerMemory }
}

/// Testable playback state and audio controller for the iPhone portrait chapter slideshow.
@MainActor
@Observable
final class PhoneChapterSlideshowModel: Identifiable {
    let id = UUID()
    let chapterID: String
    let chapterTitle: String
    let isPartnerNamedTitle: Bool
    let dateSpan: String?
    let dayCount: Int
    let isTogether: Bool
    let myName: String
    let partnerName: String
    let glossary: TranslationGlossary
    let policy: ChapterSlideshowPolicy
    let entriesByID: [String: PhoneSlideshowEntry]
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
    private(set) var controlsVisible = true
    private(set) var idleTick = 0
    private(set) var isAirPlayPickerPresented = false

    @ObservationIgnored private var slideStartTime: Date
    @ObservationIgnored private var pausedElapsed: TimeInterval = 0
    @ObservationIgnored private var waitsForOwnMusic = false
    @ObservationIgnored private let isVoiceOverRunning: @MainActor () -> Bool

    var plan: ChapterSlideshowPlan { scope == .highlights ? highlightsPlan : allPlan }
    var highlightsCount: Int { highlightsPlan.slides.count }
    var allCount: Int { allPlan.slides.count }
    var hasMultipleScopes: Bool { allCount > highlightsCount && highlightsCount > 0 }
    var slides: [SlideshowSlide] { plan.slides }
    var currentSlide: SlideshowSlide? { !isAtEnd && slides.indices.contains(currentIndex) ? slides[currentIndex] : nil }
    var currentEntry: PhoneSlideshowEntry? { currentSlide.flatMap { entriesByID[$0.id] } }
    var nextEntry: PhoneSlideshowEntry? { slides.indices.contains(currentIndex + 1) ? entriesByID[slides[currentIndex + 1].id] : nil }
    var canHideControls: Bool { isPlaying && !isAtEnd && !slides.isEmpty && !isAirPlayPickerPresented && !isVoiceOverRunning() }

    init(
        chapterID: String, chapterTitle: String, isPartnerNamedTitle: Bool = false,
        dateSpan: String?, dayCount: Int, isTogether: Bool, myName: String, partnerName: String,
        glossary: TranslationGlossary? = nil, candidates: [SlideshowCandidate],
        entriesByID: [String: PhoneSlideshowEntry], memoryCount: Int, endQuote: String?,
        endPreviewIDs: [String], reduceMotion: Bool, policy: ChapterSlideshowPolicy = .default,
        audioPlayer: SlideshowAudioPlayer? = nil,
        isVoiceOverRunning: @escaping @MainActor () -> Bool = { UIAccessibility.isVoiceOverRunning },
        now: Date = .now
    ) {
        self.chapterID = chapterID; self.chapterTitle = chapterTitle; self.isPartnerNamedTitle = isPartnerNamedTitle
        self.dateSpan = dateSpan; self.dayCount = dayCount; self.isTogether = isTogether
        self.myName = myName; self.partnerName = partnerName
        self.glossary = glossary ?? TranslationGlossary.fromAuthorNames(myName: myName, partnerName: partnerName)
        self.policy = policy; self.entriesByID = entriesByID; self.memoryCount = memoryCount
        self.endQuote = endQuote; self.endPreviewIDs = endPreviewIDs
        let player: SlideshowAudioPlayer = audioPlayer ?? .live(isMacPlatform: false)
        self.audioPlayer = player; self.ownMusic = SlideshowOwnMusic(player: player)
        self.isVoiceOverRunning = isVoiceOverRunning
        self.highlightsPlan = ChapterSlideshowPlan.build(from: candidates, scope: .highlights, reduceMotion: reduceMotion, policy: policy)
        self.allPlan = ChapterSlideshowPlan.build(from: candidates, scope: .all, reduceMotion: reduceMotion, policy: policy)
        self.scope = policy.defaultScope; self.slideStartTime = now
        self.isPlaying = !self.highlightsPlan.slides.isEmpty
    }

    static func buildInputs(
        chapter: TimelineTrip, coverID: String?, coverCandidateIDs: Set<String> = [],
        collectionMemories: [ChapterReadCollectionMemory] = [],
        isFavorite: (String) -> Bool = { _ in false }, isPartnerFavorite: (String) -> Bool = { _ in false },
        personIDsForPhoto: (String) -> Set<String> = { _ in [] }, ourPersonIDs: Set<String> = [],
        stackIDForPhoto: (String) -> String? = { _ in nil }, focusForPhoto: (String) -> CoverFocus? = { _ in nil },
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> (candidates: [SlideshowCandidate], entriesByID: [String: PhoneSlideshowEntry], memoryCount: Int, endQuote: String?, endPreviewIDs: [String]) {
        var placeNames: [String: String] = [:]
        for day in chapter.days {
            for place in day.places {
                guard let name = place.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                for item in place.items where placeNames[item.id] == nil { placeNames[item.id] = name }
            }
        }
        var candidates: [SlideshowCandidate] = []; var entriesByID: [String: PhoneSlideshowEntry] = [:]
        var photoMemoryCount = 0; var firstPhotoQuote: String?
        for snapshot in chapter.orderedItems {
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
            let ourPeople = ourPersonIDs.isEmpty ? 0 : personIDsForPhoto(snapshot.id).intersection(ourPersonIDs).count
            let partnerMemID = partnerSnippets.first(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                .map { $0.memoryID.isEmpty ? $0.id : $0.memoryID }
            candidates.append(SlideshowCandidate(
                id: snapshot.id, isVideo: snapshot.kindRaw == MediaKind.video.rawValue, isScreenshot: false,
                isCover: snapshot.id == coverID, isCoverCandidate: coverCandidateIDs.contains(snapshot.id),
                isFavorite: isFavorite(snapshot.id), partnerFavorite: isPartnerFavorite(snapshot.id),
                ownCaption: ownText, partnerCaption: partnerText, dayKey: snapshot.dayKey,
                stackKey: stackIDForPhoto(snapshot.id), ourPeople: ourPeople
            ))
            entriesByID[snapshot.id] = PhoneSlideshowEntry(
                id: snapshot.id, date: snapshot.date, placeLabel: placeNames[snapshot.id] ?? snapshot.placeHint,
                ownCaption: ownText, partnerCaption: partnerText, partnerMemoryID: partnerMemID,
                focus: focusForPhoto(snapshot.id), hasMaskedPartnerMemory: hasMaskedPartner
            )
        }
        let trimmedCollection = collectionMemories.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let tripQuote = collectionMemories.first(where: { $0.scope == .trip && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stills = candidates.filter { !$0.isVideo }
        let pool = stills.isEmpty ? candidates : stills
        var previews: [String] = []
        if let coverID, entriesByID[coverID] != nil { previews.append(coverID) }
        for c in pool where previews.count < 3 && !previews.contains(c.id) { previews.append(c.id) }
        return (candidates, entriesByID, photoMemoryCount + trimmedCollection.count, tripQuote ?? trimmedCollection.first ?? firstPhotoQuote, previews)
    }

    static func make(
        chapter: TimelineTrip, shelf: ChapterShelf, actions: PhoneActions, people: PhonePeople?,
        collectionMemories: [ChapterReadCollectionMemory], isShared: Bool, isPartnerNamedTitle: Bool,
        myName: String, partnerName: String, calendar: Calendar, locale: Locale, reduceMotion: Bool,
        policy: ChapterSlideshowPolicy = .default, audioPlayer: SlideshowAudioPlayer? = nil
    ) -> PhoneChapterSlideshowModel {
        let coverID = shelf.resolvedCoverPhotoID(for: chapter.id) ?? chapter.cover?.id
        var candidateIDs = Set(chapter.covers.map(\.id))
        if let card = shelf.cards.first(where: { $0.id == chapter.id }) { candidateIDs.formUnion(card.coverPhotoIDs) }
        var stackByPhoto: [String: String] = [:]
        for day in chapter.days {
            let orderedIDs = day.places.flatMap(\.items).map(\.id)
            for slot in shelf.daySlots(orderedPhotoIDs: orderedIDs, unpackedPhotoIDs: []) {
                guard let stackID = slot.stackID else { continue }
                for member in slot.memberIDs { stackByPhoto[member] = stackID }
            }
        }
        let ourPersonIDs = Set((people?.people ?? []).compactMap { ($0.relation?.role == .me || $0.relation?.role == .partner) ? $0.id : nil })
        let built = buildInputs(
            chapter: chapter, coverID: coverID, coverCandidateIDs: candidateIDs, collectionMemories: collectionMemories,
            isFavorite: { actions.isFavorite(photoID: $0) },
            isPartnerFavorite: { shelf.isMergedFavorite(photoID: $0) && !actions.isFavorite(photoID: $0) },
            personIDsForPhoto: { people?.personIDs(forPhoto: $0) ?? [] }, ourPersonIDs: ourPersonIDs,
            stackIDForPhoto: { stackByPhoto[$0] },
            focusForPhoto: { $0 == coverID ? shelf.coverFocus(for: chapter.id, photoID: $0) : shelf.photoFocus(for: $0) }
        )
        let dateSpan = chapter.chapterDays(calendar: calendar).map { ChapterDateRange.text($0, locale: locale) }
        let glossary = people?.translationGlossary(myName: myName, partnerName: partnerName)
            ?? PhoneTranslationGlossary.make(people: [], myName: myName, partnerName: partnerName)
        return PhoneChapterSlideshowModel(
            chapterID: chapter.id, chapterTitle: chapter.name, isPartnerNamedTitle: isPartnerNamedTitle,
            dateSpan: dateSpan, dayCount: chapter.datedDayCount, isTogether: isShared, myName: myName,
            partnerName: partnerName, glossary: glossary, candidates: built.candidates, entriesByID: built.entriesByID,
            memoryCount: built.memoryCount, endQuote: built.endQuote, endPreviewIDs: built.endPreviewIDs,
            reduceMotion: reduceMotion, policy: policy, audioPlayer: audioPlayer
        )
    }

    private static func joinedMemoryText(from snippets: [TimelineMemorySnippet]) -> String? {
        let lines = snippets.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    func startAudio() { ownMusic.slideshowOpened(); if !slides.isEmpty { audioPlayer.start() } }
    func stopAudio() { ownMusic.slideshowClosed(); audioPlayer.stop() }
    func noteActivity() { controlsVisible = true; idleTick &+= 1 }
    func hideControlsIfIdle() { if canHideControls { controlsVisible = false } }
    func setAirPlayPickerPresented(_ presented: Bool) { isAirPlayPickerPresented = presented; noteActivity() }
    func selectTrack(_ track: SlideshowTrack) { audioPlayer.selectTrack(track); noteActivity() }
    func selectSong(_ id: String) { audioPlayer.selectSong(id); noteActivity() }
    /// The photos wait while the file window or the list of songs covers them.
    func ownMusicCovers(_ covers: Bool, now: Date = .now) {
        if covers, isPlaying { togglePlayPause(now: now); waitsForOwnMusic = true }
        else if !covers, waitsForOwnMusic { waitsForOwnMusic = false; if !isPlaying, !isAtEnd { togglePlayPause(now: now) } }
    }
    func toggleMute() { audioPlayer.toggleMute(); noteActivity() }
    func elapsedOnCurrentSlide(at now: Date) -> TimeInterval { isPlaying ? max(0, now.timeIntervalSince(slideStartTime)) : pausedElapsed }

    func toggleControls() {
        guard !isAtEnd, !slides.isEmpty else { return }
        if controlsVisible { controlsVisible = false } else { noteActivity() }
    }

    func pauseForBackground(now: Date = .now) {
        guard isPlaying, !isAtEnd else { return }
        pausedElapsed = elapsedOnCurrentSlide(at: now); isPlaying = false; audioPlayer.pause(); controlsVisible = true
    }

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

    func nextSlide(now: Date = .now, userInitiated: Bool = true) {
        guard !slides.isEmpty else { return }
        turn = leaving(goesBack: false, at: now)
        pausedElapsed = 0; slideStartTime = now
        if currentIndex + 1 < slides.count {
            isAtEnd = false; currentIndex += 1
            if userInitiated { noteActivity() }
        } else {
            isAtEnd = true; isPlaying = false; audioPlayer.pause(); noteActivity()
        }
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
        if elapsedOnCurrentSlide(at: now) + 0.001 > slide.dwellDuration { nextSlide(now: now, userInitiated: false) }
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

    static func formattedQuote(_ quote: String, locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? ""
        return code.hasPrefix("zh") ? "「\(quote)」" : (code.hasPrefix("de") ? "„\(quote)“" : "“\(quote)”")
    }
}

// MARK: - Main Portrait Slideshow View

struct PhoneChapterSlideshowView: View {
    @Bindable var model: PhoneChapterSlideshowModel
    var onOpenAISettings: (@MainActor () -> Void)? = nil
    let onClose: () -> Void

    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.translationCoordinator) private var translationCoordinator

    private var motionReduced: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITestReduceMotion") { return true }
        #endif
        return reduceMotion
    }
    private var isNight: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            Paper.canvas.ignoresSafeArea()
            if model.slides.isEmpty { emptyState }
            else if model.isAtEnd { endPage.transition(.opacity) }
            else { playbackStage.transition(.opacity) }
        }
        .overlay(alignment: .top) {
            if !model.slides.isEmpty {
                let topVisible = model.controlsVisible || model.isAtEnd
                topBar.opacity(topVisible ? 1 : 0).allowsHitTesting(topVisible).accessibilityHidden(!topVisible)
                    .animation(Motion.animation(model.controlsVisible ? Motion.fadeIn : Motion.fadeOut, reduceMotion: reduceMotion), value: model.controlsVisible)
            }
        }
        .overlay(alignment: .bottom) {
            if !model.slides.isEmpty && !model.isAtEnd { bottomChrome }
        }
        .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: model.isAtEnd)
        .tint(Paper.accent)
        .statusBarHidden(!model.controlsVisible && !model.isAtEnd && !model.slides.isEmpty)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.root")
        .accessibilityAction(.escape) { onClose() }
        .sheet(isPresented: Binding(get: { model.ownMusic.isManaging }, set: { model.ownMusic.isManaging = $0 })) { PhoneSlideshowSongsSheet(music: model.ownMusic) }
        .slideshowMusicImport(model.ownMusic, inList: false)
        .onChange(of: model.ownMusic.coversPhotos) { _, covers in model.ownMusicCovers(covers) }
        .onAppear { model.startAudio(); model.noteActivity(); syncIdleTimer() }
        .onDisappear { model.stopAudio(); UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: model.isPlaying) { _, _ in syncIdleTimer() }
        .onChange(of: model.isAtEnd) { _, _ in syncIdleTimer() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { model.pauseForBackground() } }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            if UIAccessibility.isVoiceOverRunning { model.noteActivity() }
        }
        .task(id: "\(model.isPlaying)-\(model.currentIndex)-\(model.isAtEnd)-\(model.scope.rawValue)") {
            guard model.isPlaying, !model.isAtEnd, let slide = model.currentSlide else { return }
            try? await Task.sleep(for: .seconds(max(0.05, slide.dwellDuration - model.elapsedOnCurrentSlide(at: .now))))
            if !Task.isCancelled { model.advanceIfElapsed(at: .now) }
        }
        .task(id: "\(model.idleTick)-\(model.canHideControls)") {
            guard model.canHideControls else { return }
            try? await Task.sleep(for: .seconds(PhoneChapterSlideshowPolicy.controlsIdleSeconds))
            if !Task.isCancelled { model.hideControlsIfIdle() }
        }
    }

    private func syncIdleTimer() { UIApplication.shared.isIdleTimerDisabled = model.isPlaying && !model.isAtEnd && !model.slides.isEmpty }

    private var emptyState: some View {
        PaperEmptyState(
            symbol: "photo.on.rectangle.angled",
            title: String(localized: "No photos to play", table: "Review"),
            message: String(localized: "Add a few photos to this chapter to start a slideshow.", table: "Review")
        ) {
            PhoneActionButton(String(localized: "Back to Chapter", table: "Review"), kind: .prominent, size: .small, action: onClose)
                .accessibilityIdentifier("slideshow.end.back")
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            PhoneGlassButton(
                model.isAtEnd ? String(localized: "Close", table: "Review") : String(localized: "End Slideshow", table: "Review"),
                symbol: "xmark", glass: .regular, iconOnly: true, action: onClose
            )
            .fixedSize()
            .accessibilityIdentifier("slideshow.close")
            Spacer(minLength: 8)
            if !model.isAtEnd {
                VStack(spacing: 2) {
                    headerTitle
                    Text(verbatim: "\(shortScopeTitle(for: model.scope)) · \(model.currentIndex + 1) / \(model.slides.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("slideshow.header")
            }
            Spacer(minLength: 8)
            if !model.isAtEnd {
                PhoneAirPlayRoutePicker { model.setAirPlayPickerPresented($0) }.frame(width: PhoneMetrics.control, height: PhoneMetrics.control)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .accessibilityLabel(String(localized: "AirPlay", table: "Review")).accessibilityIdentifier("slideshow.airplay")
            } else { Color.clear.frame(width: PhoneMetrics.control, height: 1) }
        }
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    private var resolvedChapterTitle: String {
        ChapterReadTranslationSupport.resolvedChapterTitle(
            rawTitle: model.chapterTitle, chapterID: model.chapterID,
            isPartnerNamedTitle: model.isPartnerNamedTitle, glossary: model.glossary,
            coordinator: translationCoordinator
        )
    }

    private var headerTitle: some View {
        Text(verbatim: resolvedChapterTitle).font(PaperType.heading).foregroundStyle(Paper.ink).lineLimit(1).multilineTextAlignment(.center)
    }

    private var playbackStage: some View {
        GeometryReader { geo in
            let entry = model.currentEntry
            let hasCaption = entry?.hasWords == true
            let topReserve: CGFloat = model.controlsVisible ? 68 : 12
            let bottomReserve: CGFloat = model.controlsVisible ? 76 : 44
            let availableH = max(240, geo.size.height - topReserve - bottomReserve)
            let innerPhotoW = max(200, geo.size.width - PhoneMetrics.screenInset * 2 - 24)
            let photoSize = { (shown: PhoneSlideshowEntry?) -> CGSize in
                let maxPhotoH: CGFloat = max(160, availableH * (shown?.hasWords == true ? 0.46 : 0.68))
                let photoH: CGFloat = min(innerPhotoW * 3.0 / 4.0, maxPhotoH)
                return CGSize(width: min(innerPhotoW, photoH * 4.0 / 3.0), height: photoH)
            }
            let slideAnimation = Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)

            VStack(spacing: 16) {
                Color.clear.frame(height: topReserve)
                if let entry {
                    SlideshowPileView(
                        shownID: entry.id, turn: model.turn, stageWidth: geo.size.width, reduceMotion: motionReduced,
                        width: { photoSize(model.entriesByID[$0]).width + 24 }
                    ) { id, held in
                        if let printed = model.entriesByID[id] {
                            let own = photoSize(printed)
                            printFrame(entry: printed, width: own.width, height: own.height, held: held)
                        }
                    }
                    ZStack {
                        if hasCaption {
                            ScrollView(.vertical, showsIndicators: false) { captionSection(entry: entry) }
                                .scrollBounceBehavior(.basedOnSize).id("caption-\(entry.id)").transition(.opacity)
                        }
                    }
                    .animation(slideAnimation, value: entry.id)
                }
                Spacer(minLength: 0)
                Color.clear.frame(height: bottomReserve)
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            .animation(Motion.animation(Motion.move, reduceMotion: motionReduced), value: entry?.id)
            .animation(Motion.animation(Motion.move, reduceMotion: reduceMotion), value: model.controlsVisible)
            .onTapGesture { model.toggleControls() }
            .gesture(DragGesture(minimumDistance: 24).onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height),
                      abs(value.translation.width) >= PhoneChapterSlideshowPolicy.swipeThreshold else { return }
                if value.translation.width < 0 { model.nextSlide() } else { model.previousSlide() }
            })
            .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.stage")
            .accessibilityAction(named: String(localized: "Next photo", table: "Review")) { model.nextSlide() }
            .accessibilityAction(named: String(localized: "Previous photo", table: "Review")) { model.previousSlide() }
            .accessibilityAction(named: model.controlsVisible ? String(localized: "Hide controls", table: "Review") : String(localized: "Show controls", table: "Review")) { model.toggleControls() }
            .accessibilityAction(.escape) { onClose() }
        }
    }

    private func printFrame(entry: PhoneSlideshowEntry, width: CGFloat, height: CGFloat, held: SlideshowTurn?) -> some View {
        let usesKenBurns = model.plan.transitionStyle == .kenBurnsCrossfade && !motionReduced
        let cardShape = RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous)
        return VStack(spacing: 10) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !model.isPlaying || !usesKenBurns || held != nil)) { ctx in
                let zoomed: Double = held?.leftAt ?? model.currentSlideProgress(at: ctx.date)
                let scale: CGFloat = usesKenBurns ? 1.0 + (PhoneChapterSlideshowPolicy.kenBurnsMaxScale - 1.0) * CGFloat(zoomed) : 1.0
                PhoneSlideshowPhotoView(entry: entry, prefetchEntry: model.nextEntry).scaleEffect(scale)
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
            HStack(spacing: 12) {
                Text(verbatim: slideFooterMeta(entry)).font(.footnote).foregroundStyle(Paper.muted).lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: "\(held?.leftNumber ?? model.currentIndex + 1) / \(held?.leftCount ?? model.slides.count)")
                    .font(.footnote.monospacedDigit()).foregroundStyle(Paper.muted).accessibilityIdentifier("slideshow.counter")
            }
            .frame(width: width).padding(.bottom, 2)
        }
        .padding(12).background(isNight ? Paper.raised : Paper.printPaper, in: cardShape)
        .overlay(cardShape.strokeBorder(Paper.ink.opacity(isNight ? 0.06 : 0), lineWidth: 0.5))
        .shadow(color: Paper.shadow.opacity(isNight ? 0.34 : 0.10), radius: 14, y: 6)
    }

    @ViewBuilder
    private func captionSection(entry: PhoneSlideshowEntry) -> some View {
        let content = VStack(alignment: .leading, spacing: 10) {
            if let own = entry.ownCaption {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(Paper.accent).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(verbatim: AuthorNames.label(isOwn: true, myName: model.myName, partnerName: model.partnerName))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Paper.accent)
                    Text(verbatim: own).font(PaperType.memory).foregroundStyle(Paper.ink).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("slideshow.caption.own")
            }
            if let partner = entry.partnerCaption {
                let itemID = entry.partnerMemoryID ?? "slideshow-\(entry.id)"
                HStack(alignment: .top, spacing: 8) {
                    Circle().fill(Paper.partner).frame(width: 7, height: 7).padding(.top, 7).accessibilityHidden(true)
                    Text(verbatim: AuthorNames.label(isOwn: false, myName: model.myName, partnerName: model.partnerName))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Paper.partner).padding(.top, 1)
                    TranslatedTextBlock(
                        itemID: itemID, text: partner, author: .partner, glossary: model.glossary,
                        presentation: .expanded, font: PaperType.memory, foregroundStyle: Paper.ink,
                        translationContext: { TranslationContext(authorRoleDescription: "partner photo memory", coarsePlaceName: entry.placeLabel) },
                        onDownloadLanguagePack: { source, target in
                            guard let coordinator = translationCoordinator else { return }
                            let retry = [TranslationItemInput(id: itemID, text: partner, author: .partner, glossary: model.glossary, trigger: .manual)]
                            try await coordinator.requestLanguagePackDownload(from: source, to: target, retryItems: retry)
                        },
                        onOpenAISettings: onOpenAISettings, accessibilityIDPrefix: "slideshow.caption.partner"
                    )
                }
            } else if entry.hasMaskedPartnerMemory {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "envelope").font(.caption).foregroundStyle(Paper.partner).padding(.top, 4).accessibilityHidden(true)
                    Text(verbatim: AuthorNames.label(isOwn: false, myName: model.myName, partnerName: model.partnerName))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Paper.partner)
                    Text(verbatim: BlindBoxVisibility.sealedPartnerPlaceholder)
                        .font(.subheadline).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("slideshow.caption.partner.masked")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.captions")
        if model.controlsVisible { content.phoneCard(padding: 16) } else { content.padding(.horizontal, 4) }
    }

    private var bottomChrome: some View {
        ZStack {
            if model.controlsVisible {
                bottomControls.transition(.opacity)
            } else {
                Button { model.noteActivity() } label: {
                    Text("Tap the screen for pause, mute, and AirPlay", tableName: "Review")
                        .font(.caption).foregroundStyle(Paper.muted).multilineTextAlignment(.center)
                        .padding(.horizontal, PhoneMetrics.textInset).padding(.vertical, 12)
                }
                .buttonStyle(.plain).accessibilityIdentifier("slideshow.immersiveHint").transition(.opacity)
            }
        }
        .animation(Motion.animation(model.controlsVisible ? Motion.fadeIn : Motion.fadeOut, reduceMotion: reduceMotion), value: model.controlsVisible)
    }

    private var bottomControls: some View {
        let playLabel = model.isPlaying ? String(localized: "Pause", table: "Review") : String(localized: "Play", table: "Review")
        return HStack(spacing: 10) {
            Button { model.togglePlayPause() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 38, height: 38).background(PhoneGlass.accentFill, in: Circle())
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control).contentShape(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(playLabel).accessibilityIdentifier("slideshow.playPause")

            TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !model.isPlaying)) { ctx in
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Paper.well)
                        Capsule().fill(Paper.accent).frame(width: max(4, proxy.size.width * model.overallProgress(at: ctx.date)))
                    }
                }
                .frame(height: 5)
            }
            .frame(minWidth: 28, maxWidth: .infinity).accessibilityIdentifier("slideshow.progress").accessibilityHidden(true)

            Menu {
                Section(String(localized: "Background Music", table: "Review")) {
                    ForEach(SlideshowTrack.musicTracks) { track in
                        Button { model.selectTrack(track) } label: {
                            Label(trackTitle(track), systemImage: (!model.audioPlayer.isMuted && model.audioPlayer.selectedTrack == track) ? "checkmark" : "music.note")
                        }
                    }
                }
                if !model.ownMusic.songs.isEmpty {
                    Section(String(localized: "My Music", table: "Review")) {
                        ForEach(model.ownMusic.songs) { song in
                            Button { model.selectSong(song.id) } label: {
                                Label { Text(verbatim: song.title) } icon: {
                                    Image(systemName: !model.audioPlayer.isMuted && model.audioPlayer.selected == .song(id: song.id) ? "checkmark" : "music.note")
                                }
                            }
                        }
                    }
                }
                Section {
                    Button { model.ownMusic.startImport() } label: { Label(String(localized: "Import Music…", table: "Review"), systemImage: "plus") }
                        .disabled(model.ownMusic.isImporting).accessibilityIdentifier("slideshow.music.import")
                    if !model.ownMusic.songs.isEmpty {
                        Button { model.ownMusic.isManaging = true } label: { Label(String(localized: "Manage My Music…", table: "Review"), systemImage: "music.note.list") }
                            .accessibilityIdentifier("slideshow.music.manage")
                    }
                }
                Button { model.selectTrack(.none) } label: {
                    Label(String(localized: "Mute (visuals only)", table: "Review"), systemImage: model.audioPlayer.isMuted ? "checkmark" : "speaker.slash")
                }
            } label: {
                HStack(spacing: 4) {
                    if model.ownMusic.isImporting { SlideshowImportSpinner() } else { Image(systemName: model.audioPlayer.isMuted ? "speaker.slash" : "music.note").font(.caption) }
                    SlideshowSongTitleWidth(limit: 120) { Text(verbatim: currentMusicTitle).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8) }
                }
                .foregroundStyle(Paper.ink).padding(.horizontal, 10).frame(minHeight: PhoneMetrics.chip).background(Paper.well, in: Capsule())
            }
            .menuOrder(.fixed)
            .accessibilityLabel(String(localized: "Background Music", table: "Review")).accessibilityValue(currentMusicTitle).accessibilityIdentifier("slideshow.music")

            scopeControl
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .glassEffect(.regular.tint(Paper.raised.opacity(0.75)), in: Capsule())
        .padding(.horizontal, PhoneMetrics.screenInset).padding(.bottom, 10)
        .accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.controls")
    }

    @ViewBuilder
    private var scopeControl: some View {
        let pill = Text(verbatim: shortScopeTitle(for: model.scope))
            .font(.footnote.weight(.semibold)).foregroundStyle(Paper.accent).lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 10).frame(minHeight: PhoneMetrics.chip).background(Paper.accent.opacity(0.12), in: Capsule())
        if model.hasMultipleScopes {
            Menu {
                Button { model.setScope(.highlights) } label: {
                    Label(scopeCountLabel(for: .highlights, count: model.highlightsCount), systemImage: model.scope == .highlights ? "checkmark" : "sparkles")
                }
                Button { model.setScope(.all) } label: {
                    Label(scopeCountLabel(for: .all, count: model.allCount), systemImage: model.scope == .all ? "checkmark" : "photo.stack")
                }
            } label: { pill }
            .accessibilityLabel(String(localized: "Slideshow selection", table: "Review")).accessibilityIdentifier("slideshow.scope")
        } else {
            pill.accessibilityIdentifier("slideshow.scope")
        }
    }

    private var endPage: some View {
        let summary = model.formattedEndSummary(locale: locale)
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 20) {
                endFannedStack
                VStack(spacing: 8) {
                    Text(verbatim: resolvedChapterTitle).font(PaperType.hero).foregroundStyle(Paper.ink).multilineTextAlignment(.center)
                    if !summary.isEmpty { Text(verbatim: summary).font(.subheadline).foregroundStyle(Paper.muted).multilineTextAlignment(.center) }
                }
                if let quote = model.endQuote {
                    Text(verbatim: PhoneChapterSlideshowModel.formattedQuote(quote, locale: locale))
                        .font(PaperType.memory).foregroundStyle(Paper.ink).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).phoneCard(padding: 16).accessibilityIdentifier("slideshow.end.quote")
                }
                HStack(spacing: 12) {
                    PhoneGlassButton(String(localized: "Back to Chapter", table: "Review"), glass: .regular, action: onClose).accessibilityIdentifier("slideshow.end.back")
                    PhoneGlassButton(String(localized: "Play Again", table: "Review"), symbol: "arrow.counterclockwise", glass: .prominent) { model.replay() }
                        .accessibilityIdentifier("slideshow.end.replay")
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, PhoneMetrics.textInset).padding(.top, 48).padding(.bottom, 32).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize).accessibilityElement(children: .contain).accessibilityIdentifier("slideshow.end")
    }

    private var endFannedStack: some View {
        let ids = model.endPreviewIDs
        return ZStack {
            if ids.count > 1, let left = model.entriesByID[ids[1]] {
                endPrintCard(entry: left).rotationEffect(.degrees(reduceMotion ? 0 : -7)).offset(x: reduceMotion ? 0 : -24, y: 4)
            }
            if ids.count > 2, let right = model.entriesByID[ids[2]] {
                endPrintCard(entry: right).rotationEffect(.degrees(reduceMotion ? 0 : 7)).offset(x: reduceMotion ? 0 : 24, y: 4)
            }
            if let front = ids.first.flatMap({ model.entriesByID[$0] }) { endPrintCard(entry: front) }
        }
        .frame(height: 164).accessibilityHidden(true)
    }

    private func endPrintCard(entry: PhoneSlideshowEntry) -> some View {
        PhoneSlideshowPhotoView(entry: entry, prefetchEntry: nil, targetWidth: PhoneChapterSlideshowPolicy.endPreviewWidth, targetHeight: PhoneChapterSlideshowPolicy.endPreviewHeight)
            .frame(width: 176, height: 132).clipShape(RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous))
            .padding(6).background(isNight ? Paper.raised : Paper.printPaper, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
            .shadow(color: Paper.shadow.opacity(isNight ? 0.36 : 0.14), radius: 10, y: 4)
    }

    private func slideFooterMeta(_ entry: PhoneSlideshowEntry) -> String {
        let dateText = entry.date.map { $0.formatted(Date.FormatStyle(locale: locale).month(.abbreviated).day()) }
        let placeText = entry.placeLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [dateText, placeText?.isEmpty == false ? placeText : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func shortScopeTitle(for scope: SlideshowScope) -> String {
        scope == .highlights ? String(localized: "Highlights", table: "Review") : String(localized: "All", table: "Review")
    }

    private func scopeCountLabel(for scope: SlideshowScope, count: Int) -> String {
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

// MARK: - Zero-Flicker Photo View & Native AirPlay Route Picker

private struct PhoneSlideshowPhotoView: View {
    let entry: PhoneSlideshowEntry
    let prefetchEntry: PhoneSlideshowEntry?
    var targetWidth: Int = PhoneChapterSlideshowPolicy.renderWidth
    var targetHeight: Int = PhoneChapterSlideshowPolicy.renderHeight

    @Environment(PhoneThumbnails.self) private var thumbnails: PhoneThumbnails?
    @State private var loaded: (id: String, image: ThumbnailImage)?

    var body: some View {
        let cached: ThumbnailImage? = (loaded?.id == entry.id ? loaded?.image : nil)
            ?? thumbnails?.cachedImage(for: entry.id, width: targetWidth, height: targetHeight)
            ?? thumbnails?.bestCachedImage(for: entry.id)
        ZStack {
            Paper.well
            if let cached { PhoneFocusedFill(image: cached, focus: entry.focus) }
        }
        .clipped()
        .task(id: "\(entry.id)-\(targetWidth)x\(targetHeight)-\(thumbnails?.edition(of: entry.id) ?? 0)") {
            guard let thumbnails else { return }
            if let full = await thumbnails.image(for: entry.id, width: targetWidth, height: targetHeight), !Task.isCancelled {
                loaded = (entry.id, full)
            }
            if let nextID = prefetchEntry?.id, !Task.isCancelled {
                await thumbnails.prefetch(photoIDs: [nextID], pixelSize: (targetWidth, targetHeight), maxConcurrency: 1)
            }
        }
    }
}

private struct PhoneAirPlayRoutePicker: UIViewRepresentable {
    let onPickerPresentedChanged: @MainActor (Bool) -> Void

    @MainActor
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onPickerPresentedChanged: @MainActor (Bool) -> Void
        init(onPickerPresentedChanged: @MainActor @escaping (Bool) -> Void) { self.onPickerPresentedChanged = onPickerPresentedChanged }
        nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor [weak self] in self?.onPickerPresentedChanged(true) }
        }
        nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor [weak self] in self?.onPickerPresentedChanged(false) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onPickerPresentedChanged: onPickerPresentedChanged) }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.delegate = context.coordinator; picker.tintColor = UIColor(Paper.accent)
        picker.activeTintColor = UIColor(Paper.accent); picker.prioritizesVideoDevices = false
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        context.coordinator.onPickerPresentedChanged = onPickerPresentedChanged
        uiView.tintColor = UIColor(Paper.accent); uiView.activeTintColor = UIColor(Paper.accent)
    }
}
