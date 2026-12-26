import MomentsCore
import SwiftUI
import UIKit

/// Pure translation coordination helpers for `WritingPage`:
/// - Collects partner-authored memories and replies on the current photo in
///   visual order (excluding own memories/replies, which stay untranslated).
/// - Deduplicates missing offline language-pack prompts so only the first
///   missing-pack item on the page displays "Tap to download language".
/// - Retries the whole page's partner items once the user completes an
///   explicit language-pack download on that first item.
enum PhoneWritingTranslationSupport {
    static func memoryItemID(for item: WritingMemoryItem) -> String {
        item.memoryID.isEmpty ? "memory-\(item.id)" : item.memoryID
    }

    static func partnerTranslationItems(
        memories: [WritingMemoryItem],
        glossary: TranslationGlossary = .empty,
        commentsByMemoryID: (String) -> [PhoneComment]
    ) -> [TranslationItemInput] {
        var items: [TranslationItemInput] = []
        for memory in memories {
            if memory.isMasked { continue }
            if !memory.isOwn,
               !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(
                    TranslationItemInput(
                        id: memoryItemID(for: memory),
                        text: memory.text,
                        author: .partner,
                        glossary: glossary
                    )
                )
            }
            guard !memory.memoryID.isEmpty else { continue }
            let threads = PhoneCommentThread.threads(commentsByMemoryID(memory.memoryID))
            for thread in threads {
                let orderedComments: [PhoneComment] = [thread.root] + thread.replies
                for comment in orderedComments {
                    guard !comment.isOwn,
                          !comment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        continue
                    }
                    items.append(
                        TranslationItemInput(
                            id: comment.id,
                            text: comment.text,
                            author: .partner,
                            glossary: glossary
                        )
                    )
                }
            }
        }
        return items
    }

    @MainActor
    static func firstMissingLanguagePackItemID(
        in items: [TranslationItemInput],
        coordinator: TranslationCoordinator?
    ) -> String? {
        guard let coordinator, coordinator.isAutoTranslateEnabled else { return nil }
        for item in items {
            if case .needsLanguagePack = coordinator.state(for: item) {
                return item.id
            }
        }
        return nil
    }

    static func showsLanguagePackPrompt(
        for itemID: String,
        firstMissingItemID: String?
    ) -> Bool {
        firstMissingItemID == nil || firstMissingItemID == itemID
    }

    @MainActor
    static func downloadLanguagePackAndRetryPage(
        from source: TranslationLanguage,
        to target: TranslationLanguage,
        pageItems: [TranslationItemInput],
        coordinator: TranslationCoordinator?
    ) async throws {
        guard let coordinator else { return }
        try await coordinator.requestLanguagePackDownload(
            from: source,
            to: target,
            retryItems: pageItems
        )
    }

    static func memoryContext(
        memoryID: String,
        comments: [PhoneComment],
        coarsePlaceName: String?
    ) -> TranslationContext {
        CloudAITranslationEngine.makePhotoContext(
            forPhotoID: memoryID,
            excludingReplyID: nil,
            replies: comments.map { (reply: PhoneComment) in
                CloudAITranslationEngine.SamePhotoReply(
                    id: reply.id,
                    mediaID: memoryID,
                    text: reply.text,
                    createdAt: reply.createdAt
                )
            },
            authorRoleDescription: "partner memory",
            coarsePlaceName: coarsePlaceName
        )
    }
}

/// Pure blind-box display helper for `WritingPage` (`MemoryDisplaySurface.detail`):
/// masks sealed partner memories with the approved `Recent.xcstrings` placeholder
/// until this person saves a non-empty own memory on the same photo, reusing
/// `BlindBoxVisibility` / `TimelineItemSnapshot.isMasked` with zero forked rules.
enum PhoneWritingBlindBoxSupport {
    static func orderedMemories(
        for photo: TimelineItemSnapshot,
        ownMemoryText: String?,
        savedOwnMemoryText: String?,
        unsentMemoryIDs: Set<String>,
        openedMemoryID: String?,
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> [WritingMemoryItem] {
        let trimmedSavedOwn: String? = {
            let value = savedOwnMemoryText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }()
        let stored: [WritingMemoryInput] = photo.memories.map { (snippet: TimelineMemorySnippet) in
            let masked: Bool = {
                guard ritualsEnabled, !snippet.isOwn else { return false }
                if let trimmedSavedOwn {
                    return BlindBoxVisibility.shouldMaskPartner(
                        partnerText: snippet.text,
                        partnerSealed: snippet.isSealedUntilBothWritten,
                        ownText: trimmedSavedOwn,
                        surface: .detail,
                        enabled: true
                    )
                }
                return photo.isMasked(snippet, surface: .detail, enabled: true)
            }()
            return WritingMemoryInput(
                memoryID: snippet.memoryID,
                text: masked ? BlindBoxVisibility.sealedPartnerPlaceholder : snippet.text,
                isOwn: snippet.isOwn,
                isMasked: masked
            )
        }
        return WritingPageLayout.orderedMemories(
            from: stored,
            ownMemoryText: ownMemoryText,
            unsentMemoryIDs: unsentMemoryIDs,
            openedMemoryID: openedMemoryID
        )
    }

    /// Prefill text for `PhonePostcardSheet`: skips masked partner entries so
    /// neither sealed partner prose nor the blind-box placeholder prefills a card.
    static func postcardInitialMessage(from memories: [WritingMemoryItem]) -> String {
        memories.first(where: { !$0.isMasked })?.text ?? ""
    }
}

/// Pure weather request & visibility helpers for `WritingPage`.
/// Builds the ~10 km coarse `WeatherRequest` from a photo's `TimelineItemSnapshot`
/// and resolves the visible `DayWeatherSnapshot` only when weather is enabled.
enum WritingWeatherSupport {
    static func request(
        for photo: TimelineItemSnapshot,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> WeatherRequest? {
        guard let latitude = photo.latitude, let longitude = photo.longitude else {
            return nil
        }
        if let dayKey = photo.dayKey,
           let coordinate = CoarseGeoCoordinate(latitude: latitude, longitude: longitude),
           let key = WeatherQueryKey(coordinate: coordinate, dayKey: dayKey)
        {
            return WeatherRequest(key: key)
        }
        return WeatherRequest.make(
            latitude: latitude,
            longitude: longitude,
            captureDate: photo.date,
            timeZone: timeZone
        )
    }

    static func visibleSnapshot(
        for photo: TimelineItemSnapshot,
        request: WeatherRequest?,
        isEnabled: Bool,
        cachedLookup: (WeatherRequest) -> DayWeatherSnapshot?,
        loadedByPhotoID: [String: DayWeatherSnapshot]
    ) -> DayWeatherSnapshot? {
        guard isEnabled, let request else {
            return nil
        }
        if let cached = cachedLookup(request) {
            return cached
        }
        if let loaded = loadedByPhotoID[photo.id], loaded.key == request.key {
            return loaded
        }
        return nil
    }

    static func visibleSnapshot(
        for photo: TimelineItemSnapshot,
        isEnabled: Bool,
        cachedLookup: (WeatherRequest) -> DayWeatherSnapshot?,
        loadedByPhotoID: [String: DayWeatherSnapshot],
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> DayWeatherSnapshot? {
        visibleSnapshot(
            for: photo,
            request: request(for: photo, timeZone: timeZone),
            isEnabled: isEnabled,
            cachedLookup: cachedLookup,
            loadedByPhotoID: loadedByPhotoID
        )
    }

    /// Updates or clears the loaded snapshot entry for `photoID` after a fetch completes.
    static func applyFetchedResult(
        _ fetched: DayWeatherSnapshot?,
        for photoID: String,
        in loadedByPhotoID: inout [String: DayWeatherSnapshot]
    ) {
        loadedByPhotoID[photoID] = fetched
    }
}

/// Leaf view isolating `@Environment(\.translationCoordinator)` and
/// `statesByLookupKey` observation strictly to the memories list inside
/// `WritingPage` so translation state updates never rebuild `WritingPage.body`,
/// the fixed-viewport media stage, zoom gestures, or toolbar.
private struct WritingMemoriesTranslationList<Content: View>: View {
    let pageTranslationItems: [TranslationItemInput]
    @ViewBuilder let content: (
        _ firstMissingPackItemID: String?,
        _ onDownloadLanguagePack: @escaping @MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void
    ) -> Content

    @Environment(\.translationCoordinator) private var translationCoordinator

    var body: some View {
        let firstMissingPackItemID: String? = PhoneWritingTranslationSupport.firstMissingLanguagePackItemID(
            in: pageTranslationItems,
            coordinator: translationCoordinator
        )
        let downloadLanguagePack: @MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void = { source, target in
            try await PhoneWritingTranslationSupport.downloadLanguagePackAndRetryPage(
                from: source,
                to: target,
                pageItems: pageTranslationItems,
                coordinator: translationCoordinator
            )
        }
        content(firstMissingPackItemID, downloadLanguagePack)
    }
}

/// One photo full-screen with its memories, where this person writes theirs
/// (mock-ups B1–B3, C10, N4, motion E1–E4, and Item 106 Option 1):
/// - Single persistent fixed-viewport `ZStack` media stage anchored at physical
///   window `(0, 0)` with locked `UIWindowScene` dimensions (`.ignoresSafeArea(.all)`)
///   so `TabBar` / `NavigationBar` visibility changes during push/pop move the
///   photo by 0.0pt.
/// - Resting centered full-width `.scaledToFit()` photo when keyboard is closed,
///   gliding smoothly upward via pure GPU `.offset(y:)` right below `<` / `Done`
///   without shrinking when keyboard opens, paired with a compact 1→9 line
///   upward-growing floating warm-paper card (Item 106 Approved 1A).
struct WritingPage: View {
    let photoID: String
    let memoryID: String?
    let opensForWriting: Bool
    let zoomSession: PhonePhotoZoomSession?
    let localDeck: PhoneRecentPhotoDeck?
    private let weatherService: WeatherKitService?

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneThumbnails.self) private var thumbnails
    @Environment(PhoneRouter.self) private var router
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneDailyStore.self) private var daily: PhoneDailyStore?
    @Environment(\.writingSupplementary) private var writingSupplementary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    private var reduceMotion: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITestReduceMotion") {
            return true
        }
        #endif
        return systemReduceMotion
    }
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @Namespace private var aiBadgeNamespace

    @State private var currentPhotoID: String?
    @State private var lockedPagingScope: WritingPagingScope?
    @State private var momentsPhotoIDsCache = WritingMomentsPhotoIDsCache()
    @State private var mode: WritingPageMode = .reading
    @State private var configuredPhotoID: String?
    @State private var draftHasUnsavedEdits = false
    @State private var hasSavedDraftInSitting = false
    @State private var lastFinishedCount = 0
    @State private var acknowledgedOrganizedCount = 0
    @State private var isDismissing = false
    @State private var sentPlaneTrigger = 0
    @State private var photoBrightness: Double?
    @State private var isShowingPlaceDescription = false
    @State private var isShowingExpandedEditor = false
    @State private var isShowingPostcard = false
    @State private var skipNextPlaceAnimation = false
    @State private var presentingVersions: WritingMemoryVersionHistory?
    @State private var activeCommentTarget: CommentsComposerTarget?
    @State private var focusedNotificationKey: String?
    @State private var supplementaryByPhotoID: [String: WritingSupplementaryData] = [:]
    @State private var dayWeatherByPhotoID: [String: DayWeatherSnapshot] = [:]
    @State private var weatherSettingsToken = 0
    @State private var localDraftText = ""
    @State private var localDraftBaseline = ""
    /// The Recent photo being typed under. The photo may join the library
    /// meanwhile; the page follows only once the box is left, so the open text
    /// field keeps its words.
    @State private var localSittingPhotoID: String?
    @State private var boxSittings = BoxSittings()
    /// The background settled the page to reading. Typing on goes on in the
    /// same box (`PhoneActions.commitForBackground`).
    @State private var isBoxSetAside = false
    /// What a Recent field held before the background saved it.
    @State private var localWordsBeforeBox: String?
    /// The page photo last shown from the library (`showRecentWordsIfPhotoLeft`).
    @State private var libraryShownPhotoID: String?
    /// Unsent daily words given back to a photo not in the library yet, and
    /// what the box held before.
    @State private var localUnsentWords: (draftIDs: Set<String>, given: String, previous: String)?
    /// Who the words given back on this photo were written for; empty when
    /// the person must choose.
    @State private var unsentWordsRecipients: [DailyRecipient]?
    @State private var localAutosaveTask: Task<Void, Never>?
    @State private var quickSendState: DailyQuickSendState?
    @State private var quickSendErrorMessage: String?
    @State private var isShowingRecipientPicker = false
    @State private var circleSheet: WritingCircleSheetPresentation?
    @State private var pendingSendAfterCircleCreate = false
    @State private var didSendDailyQuickSend = false
    @State private var externalShareItems: [Any]?
    @State private var quickSendManualFlag = QuickSendManualFlag()

    @State private var backShown = false
    @State private var trailingShown = false
    @State private var panelShown = false

    @State private var dragTranslationY: CGFloat = 0
    @State private var isDraggingVertically = false
    @State private var crossedCloseThreshold = false
    @State private var favoritePulse = false
    @State private var fixedWindowSize: CGSize = Self.currentWindowMetrics().size
    @State private var fixedSafeTop: CGFloat = Self.currentWindowMetrics().safeTop
    @State private var fixedSafeBottom: CGFloat = Self.currentWindowMetrics().safeBottom
    @State private var bottomOverlayHeight: CGFloat = 0
    @State private var readingContentHeight: CGFloat = 0
    @State private var loadedAspectRatioByPhotoID: [String: Double] = [:]
    @State private var pendingFocusOnTypingAppear = false
    @State private var hasConsumedInitialWriteEntry = false

    // Fullscreen viewing, the system zoom container (`PhoneNativeZoomScrollView`,
    // maple 2026-12-12) and native media playback (A-12).
    @State private var isChromeHidden = false
    @State private var isEditingVoiceTranscript = false
    @State private var isPhotoZoomed = false
    @State private var zoomResetToken = 0
    @State private var liveGestureProviders = WritingLiveGestureProviders()
    @State private var playbackInfo: PhoneMediaPlaybackInfo?
    @State private var playbackMode: PhoneMediaPlaybackMode = .stillPhoto
    @State private var videoController = PhoneVideoPlaybackController()
    @State private var livePhotoLoader = PhoneLivePhotoLoader()
    @State private var livePhotoPlayTrigger = 0
    @State private var isLivePhotoPlaying = false
    @State private var isScrubbingFilmstrip = false

    @FocusState private var isEditorFocused: Bool
    /// Height of everything in the typing box, also of what it has no room for.
    @State private var typingContentHeight: CGFloat = 0
    /// The last change was at the end of the words, where the cursor then is.
    @State private var typesAtTheEnd = true
    @State private var typingFieldHeight: CGFloat = 0
    private static let typingFieldID = "writing.typing.field"
    @FocusState private var focusedCommentTarget: CommentsComposerTarget?

    init(
        photoID: String,
        memoryID: String?,
        opensForWriting: Bool = false,
        zoomSession: PhonePhotoZoomSession? = nil,
        localDeck: PhoneRecentPhotoDeck? = nil,
        weatherService: WeatherKitService? = nil
    ) {
        self.photoID = photoID
        self.memoryID = memoryID
        self.opensForWriting = opensForWriting
        self.zoomSession = zoomSession
        self.localDeck = localDeck
        self.weatherService = weatherService
    }

    private struct WeatherTaskKey: Equatable {
        let photoID: String
        let request: WeatherRequest?
        let settingsToken: Int
    }

    private var resolvedWeatherService: WeatherKitService {
        weatherService ?? .shared
    }

    private var isWeatherEnabled: Bool {
        weatherService?.isFeatureEnabled ?? WeatherSettings.isEnabled()
    }

    private var isUsingSystemZoom: Bool {
        zoomSession?.usesSystemZoom ?? false
    }

    private var activePhotoID: String {
        if localDeck != nil {
            return currentPhotoID ?? photoID
        }
        return shelf.primaryPhotoID(for: currentPhotoID ?? photoID)
    }

    private var activeDeckPhoto: RecentLocalPhoto? {
        localDeck?.photo(for: activePhotoID)
    }

    /// Underlying `MediaItem.id` when the active page belongs to `ChapterShelf`
    /// (always set for regular routes, and set for library-backed photos inside
    /// a `localDeck`). `nil` for local-only Apple Photos assets not yet in the library.
    private var activeLibraryPhotoID: String? {
        if let localDeck {
            guard localSittingPhotoID != activePhotoID else { return nil }
            return localDeck.libraryPhotoID(for: activePhotoID, in: shelf)
        }
        return activePhotoID
    }

    private var activeLibraryPhoto: TimelineItemSnapshot? {
        activeLibraryPhotoID.flatMap { shelf.photo(id: $0) }
    }

    private var isLocalOnlyPhoto: Bool {
        activeLibraryPhoto == nil && activeDeckPhoto != nil
    }

    /// True target `MediaItem.id` for own-memory edits/writes: updates an
    /// existing own memory on whichever folded item owns it, and writes a
    /// brand-new own memory to `activeLibraryPhotoID` (the primary item).
    private var ownWritingTargetID: String {
        if let libraryID = activeLibraryPhotoID {
            return shelf.ownWritingTargetPhotoID(for: libraryID)
        }
        return activePhotoID
    }

    private var activeMemoryID: String? {
        let initialCanonical = shelf.primaryPhotoID(for: photoID)
        return (activePhotoID == photoID || activePhotoID == initialCanonical) ? memoryID : nil
    }

    private var activeOpensForWriting: Bool {
        let initialCanonical = shelf.primaryPhotoID(for: photoID)
        let isInitialPhoto: Bool = activePhotoID == photoID || activePhotoID == initialCanonical
        return WritingPageLayout.effectiveOpensForWriting(
            routeOpensForWriting: opensForWriting,
            isInitialPhoto: isInitialPhoto,
            hasConsumedInitialWriteEntry: hasConsumedInitialWriteEntry
        )
    }

    private var isZoomed: Bool {
        isPhotoZoomed
    }

    private var isPhotoCurrentlyZoomed: Bool {
        isZoomed || (liveGestureProviders.isZoomed?() ?? false) || (zoomSession?.isZoomedProvider?() ?? false)
    }

    private var isPhotoCurrentlyPinching: Bool {
        (liveGestureProviders.isPinching?() ?? false) || (zoomSession?.isPinchingProvider?() ?? false)
    }

    private var hasMultipleActiveTouches: Bool {
        (liveGestureProviders.hasMultipleTouches?() ?? false)
            || (zoomSession?.hasMultipleTouchesProvider?() ?? false)
    }

    private var hasPresentedModalSheet: Bool {
        presentingVersions != nil
            || isShowingExpandedEditor
            || (zoomSession?.hasPresentedViewControllerProvider?() ?? false)
    }

    private var isAnyWritingInputFocused: Bool {
        isEditorFocused || focusedCommentTarget != nil || isEditingVoiceTranscript
    }

    /// Only the Moments modal route (`zoomSession != nil`, Reduce Motion
    /// `.crossDissolve`) blocks pull-down dismissal while the typing keyboard
    /// is focused (matching system `.zoom`). `NavigationStack` routes
    /// (`zoomSession == nil`: Chapters, Recent, deep links) allow pulling down
    /// directly while typing so the memory auto-saves and dismisses.
    private var blocksKeyboardDismiss: Bool {
        Self.blocksKeyboardDismissOnFallbackPan(hasZoomSession: zoomSession != nil)
    }

    static func blocksKeyboardDismissOnFallbackPan(hasZoomSession: Bool) -> Bool {
        hasZoomSession
    }

    private var isFallbackDismissBlocked: Bool {
        PhotoZoomDismissPolicy.shouldBlockFallbackPan(
            hasMultipleTouches: hasMultipleActiveTouches,
            isZoomed: isPhotoCurrentlyZoomed,
            isPinching: isPhotoCurrentlyPinching,
            isEditorFocused: isAnyWritingInputFocused,
            blocksWhenEditorFocused: blocksKeyboardDismiss,
            hasPresentedSheet: hasPresentedModalSheet
        )
    }

    private func scrubberVisibilityDecision(photoCount: Int) -> ViewerScrubberPolicy.VisibilityDecision {
        ViewerScrubberPolicy.evaluate(ViewerScrubberPolicy.VisibilityInput(
            photoCount: photoCount, mode: mode, isInputFocused: isAnyWritingInputFocused || actions.voiceRecordingPhotoID != nil,
            isChromeHidden: isChromeHidden, isPhotoZoomed: isPhotoZoomed,
            isDraggingToDismiss: isDraggingVertically, isDismissing: isDismissing,
            hasPresentedSheet: hasPresentedModalSheet || isShowingQuickSendModal || isShowingPostcard,
            isPanelShown: panelShown, isShowingPlaceDescription: isShowingPlaceDescription,
            isScrubbing: isScrubbingFilmstrip
        ))
    }

    private var isImmersiveFullscreen: Bool {
        !isEditorFocused && (isChromeHidden || isZoomed)
    }

    private var effectivePagingScope: WritingPagingScope {
        lockedPagingScope ?? WritingPagingScope.resolve(tab: router.tab, path: router.rootPath)
    }

    private var pagingPhotoIDs: [String] {
        if let localDeck {
            return localDeck.orderedIDs.isEmpty ? [activePhotoID] : localDeck.orderedIDs
        }
        switch effectivePagingScope {
        case .momentsGrid:
            // Snapshot the initial visible Moments result set (respecting active
            // filters or search queries) so writing a memory, toggling favorite,
            // or background shelf rebuilds stay inside the filtered set instead
            // of expanding back to the full library.
            let revision: Int = shelf.revision
            let currentID: String = activePhotoID
            if let resolved = momentsPhotoIDsCache.resolve(
                revision: revision,
                cardCount: shelf.cards.count,
                isShelfBuilt: shelf.isBuilt,
                activePhotoID: currentID,
                displayedPhotoIDs: {
                    MomentsGridProjection.displayedPhotoIDs(
                        forShelfRevision: revision,
                        containing: currentID
                    )
                },
                photoExists: { [shelf] id in
                    shelf.photo(id: id) != nil
                },
                allGridPhotoIDs: { [shelf] in
                    MomentsGridProjection.allGridPhotoIDs(from: shelf)
                }
            ) {
                return resolved
            }
            return chapterPhotoIDs
        case .chapter:
            return chapterPhotoIDs
        }
    }

    private var chapterPhotoIDs: [String] {
        guard let chapterID = shelf.chapterID(containingPhoto: activePhotoID),
              let chapter = shelf.chapter(id: chapterID) else {
            return [activePhotoID]
        }
        let ids: [String] = chapter.orderedItems.map(\.id)
        return ids.isEmpty ? [activePhotoID] : ids
    }

    private var supplementaryTaskKey: String {
        guard let libraryID = activeLibraryPhotoID else {
            return "local|\(activePhotoID)"
        }
        let targetID: String = ownWritingTargetID
        let finished: Int = actions.memoryFinishedCount[targetID] ?? 0
        let fixNoteID: String = actions.placeFix(for: targetID)?.noteID
            ?? actions.placeFix(for: libraryID)?.noteID
            ?? ""
        return "\(libraryID)|\(shelf.revision)|\(actions.aiRevision)|\(finished)|\(fixNoteID)"
    }

    var body: some View {
        let _ = shelf.cards
        let currentID: String = activePhotoID
        let libraryID: String? = activeLibraryPhotoID
        let writingTargetID: String = ownWritingTargetID
        let photo: TimelineItemSnapshot? = activeLibraryPhoto
        let deckPhoto: RecentLocalPhoto? = activeDeckPhoto
        let hasDisplayablePhoto: Bool = photo != nil || deckPhoto != nil
        let localImageLoader: PhoneLocalPhotoImageLoader? = localDeck?.makeImageLoader(
            thumbnails: thumbnails,
            shelf: shelf
        )
        let memories: [WritingMemoryItem] = orderedMemories(for: photo, localDeckPhoto: deckPhoto)
        let isFavorite: Bool = libraryID.map { id in
            shelf.foldedPhotoIDs(for: id).contains { actions.isFavorite(photoID: $0) }
        } ?? false
        let zoomChromeOpacity: Double = zoomSession?.chromeOpacity ?? 1.0
        let dragScale: CGFloat = (reduceMotion || isUsingSystemZoom) ? 1 : CGFloat(PhotoDismissDrag.scale(for: Double(dragTranslationY)))
        let dragOpacity: Double = isUsingSystemZoom ? 0.0 : PhotoDismissDrag.backdropOpacity(for: Double(dragTranslationY))
        let dragFadeOpacity: Double = isUsingSystemZoom
            ? zoomChromeOpacity
            : (dragTranslationY > 0 ? max(0, 1 - Double(dragTranslationY) / PhotoDismissDrag.dismissDistance) : 1)
        let fullscreen: Bool = isImmersiveFullscreen
        let stageBackgroundTone: Color = fullscreen ? Color.black : Paper.canvas
        let activeIDs: [String] = pagingPhotoIDs
        let scrubberDecision: ViewerScrubberPolicy.VisibilityDecision = scrubberVisibilityDecision(photoCount: activeIDs.count)
        let activeThumbnailEdition: Int = libraryID.map { thumbnails.edition(of: $0) } ?? 0
        let fullViewport = WritingComposerMetrics.mediaViewportDimensions(
            screenWidth: Double(fixedWindowSize.width),
            screenHeight: Double(fixedWindowSize.height)
        )
        let fullViewportSize = CGSize(width: fullViewport.width, height: fullViewport.height)
        let quantizedLongEdge: Int = PhoneThumbnails.quantizedScreenLongEdge(
            for: fullViewportSize,
            scale: displayScale
        )
        let stageOffsetY: CGFloat = hasDisplayablePhoto
            ? photoStageVerticalOffset(
                activeID: currentID,
                viewportSize: fullViewportSize,
                fullscreen: fullscreen,
                isScrubberVisible: scrubberDecision.isVisible,
                zoomChromeOpacity: zoomChromeOpacity
            )
            : 0
        let topBarGlass: PhoneGlass = resolvedTopBarGlass(
            hasPhoto: hasDisplayablePhoto,
            activeID: currentID,
            viewportSize: fullViewportSize,
            photoOffsetY: stageOffsetY
        )

        ZStack(alignment: .topLeading) {
            // Layer 0 + Layer 1: Persistent full-window backdrop & media stage
            // locked to `fixedWindowSize` from `UIWindowScene` and anchored at
            // `.topLeading` `(0, 0)` with `.ignoresSafeArea(.all)`. Because it
            // NEVER reads a child `GeometryReader`, restoring the 83pt bottom
            // TabBar on Frame 0 of pop moves the photo by 0.0pt.
            Color.clear
                .overlay(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        stageBackgroundTone
                            .opacity(dragOpacity)
                            .frame(width: fullViewportSize.width, height: fullViewportSize.height)
                            .animation(
                                Self.chromeToggleAnimation(hiding: fullscreen),
                                value: fullscreen
                            )

                        Group {
                            if hasDisplayablePhoto {
                                fixedViewportMediaStage(
                                    activeID: currentID,
                                    photoIDs: activeIDs,
                                    activeThumbnailEdition: activeThumbnailEdition,
                                    viewportSize: fullViewportSize,
                                    stageOffsetY: stageOffsetY,
                                    dragScale: dragScale,
                                    customImageLoader: localImageLoader
                                )
                            } else if !shelf.isBuilt {
                                WaitingIndicator()
                                    .frame(width: fullViewportSize.width, height: fullViewportSize.height)
                            } else {
                                unavailablePhotoState
                                    .padding(.top, fixedSafeTop + PhoneMetrics.control + 48)
                                    .frame(width: fullViewportSize.width, height: fullViewportSize.height)
                            }
                        }
                        .frame(width: fullViewportSize.width, height: fullViewportSize.height, alignment: .topLeading)

                        // Leading-edge interactive-pop lane (Item 106 M2c + #643 + #644):
                        // sits as a sibling ABOVE the horizontal photo pager
                        // (`PhonePhotoPagerView`) and strictly between the top bar and
                        // bottom card so leading-edge back-swipes hit a view outside the
                        // horizontal `UICollectionView` without overlapping `<` Back or
                        // bottom card controls. Kept inside this `.overlay` so its fixed
                        // `laneHeight` never expands the outer `ZStack` when the software
                        // keyboard shrinks the safe area; while any writing/comment input
                        // is focused, trims to the upper half so edge swipe-back stays
                        // available above the card and keyboard.
                        if hasDisplayablePhoto, !isZoomed, activeIDs.count > 1 {
                            let topLaneInset: CGFloat = fixedSafeTop + PhoneMetrics.control + 20
                            let bottomLaneInset: CGFloat = isAnyWritingInputFocused
                                ? fullViewportSize.height * 0.50
                                : min(220, fullViewportSize.height * 0.25)
                            let laneHeight: CGFloat = max(120, fullViewportSize.height - topLaneInset - bottomLaneInset)
                            WritingLeadingEdgePopLane()
                                .frame(width: PhoneInteractivePopPolicy.leadingEdgeBand, height: laneHeight)
                                .padding(.top, topLaneInset)
                        }
                    }
                    .frame(width: fullViewportSize.width, height: fullViewportSize.height, alignment: .topLeading)
                }
                .ignoresSafeArea(.all)
                .task(id: PhoneMediaPlaybackTaskKey.make(photoID: currentID, info: resolvedPlaybackInfo(for: currentID))) {
                    await resolveMediaPlayback(for: currentID, screenSize: fullViewportSize)
                }
                .task(id: "\(currentID)|\(activeIDs.count)|\(quantizedLongEdge)") {
                    await prewarmAdjacentPhotos(
                        around: currentID,
                        in: activeIDs,
                        longEdgePixels: quantizedLongEdge,
                        customImageLoader: localImageLoader
                    )
                }

            // Layers 2–5: Safe-area-aware chrome & floating overlays.
            ZStack {
                // Layer 2: Paper plane sent animation centered over the unshrunk photo.
                if hasDisplayablePhoto {
                    PhonePaperPlaneSent(trigger: sentPlaneTrigger, brightness: photoBrightness)
                        .allowsHitTesting(false)
                        .ignoresSafeArea(.keyboard)
                }

                // Layer 3: Fullscreen video controls (when chrome is hidden on a video).
                if fullscreen, hasDisplayablePhoto, case .playableVideo = playbackMode {
                    VStack {
                        Spacer(minLength: 0)
                        videoControlsBar(dragFadeOpacity: dragFadeOpacity)
                            .padding(.bottom, 32)
                    }
                    .ignoresSafeArea(.keyboard)
                    .transition(.opacity)
                }

                // Layer 4: Top floating glass bar (respects top safe area, ignores keyboard).
                VStack {
                    topBar(
                        isFavorite: isFavorite,
                        hasPhoto: hasDisplayablePhoto,
                        showsFavorite: photo != nil,
                        showsPostcard: photo != nil && photo?.kindRaw != MediaKind.video.rawValue,
                        glass: topBarGlass
                    )
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.top, 8)
                    if actions.isVoiceMemoriesEnabled, let notice = actions.voiceInterruptionNotice {
                        PhoneVoiceInterruptionToast(message: notice) { actions.dismissVoiceNotices() }
                            .padding(.horizontal, PhoneMetrics.screenInset)
                            .padding(.top, 6)
                            .transition(.opacity)
                    }
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(.keyboard)
                .opacity((fullscreen ? 0 : 1) * zoomChromeOpacity)
                .allowsHitTesting(!fullscreen && zoomChromeOpacity > 0.5)
                .animation(
                    Self.chromeToggleAnimation(hiding: fullscreen),
                    value: fullscreen
                )

                // Layer 5: Floating bottom overlay (Approved 1A 1→9 line upward-growing
                // compact card or reading card). Respects bottom safe area AND keyboard
                // safe area ONLY here so it rides flush above the keyboard!
                if hasDisplayablePhoto {
                    GeometryReader { (overlayProxy: GeometryProxy) in
                        let topBarReserve: CGFloat = PhoneMetrics.control + 20
                        VStack(spacing: 0) {
                            Color.clear
                                .frame(height: topBarReserve)
                                .allowsHitTesting(false)

                            Spacer(minLength: 0)

                            VStack(spacing: 0) {
                                if mode == .reading, case .playableVideo = playbackMode {
                                    videoControlsBar(dragFadeOpacity: dragFadeOpacity)
                                        .padding(.bottom, 10)
                                        .transition(.opacity)
                                }

                                if scrubberDecision.isVisible {
                                    PhoneViewerFilmstripBar(
                                        itemIDs: activeIDs, currentID: currentID,
                                        activeAspectRatio: resolvedAspectRatio(for: currentID) ?? (4.0 / 3.0),
                                        reduceMotion: reduceMotion, thumbnails: thumbnails,
                                        customImageLoader: localImageLoader,
                                        aspectRatioForPhoto: { resolvedAspectRatio(for: $0) },
                                        onSelect: { switchToPhoto($0) },
                                        onScrubbingChange: { isScrubbingFilmstrip = $0 }
                                    )
                                    .padding(.bottom, CGFloat(ViewerScrubberPolicy.Configuration.approved.spacingAboveMemoryCard))
                                    .allowsHitTesting(scrubberDecision.allowsInteraction)
                                    .transition(.opacity)
                                }

                                Group {
                                    if let photo {
                                        floatingBottomOverlay(
                                            photo: photo,
                                            memories: memories,
                                            screenHeight: fullViewportSize.height,
                                            availableOverlayHeight: overlayProxy.size.height
                                        )
                                    } else if let deckPhoto {
                                        floatingLocalBottomOverlay(
                                            localPhoto: deckPhoto,
                                            memories: memories,
                                            screenHeight: fullViewportSize.height,
                                            availableOverlayHeight: overlayProxy.size.height
                                        )
                                    }
                                }
                                .padding(.horizontal, PhoneMetrics.screenInset)
                            }
                            .padding(.bottom, (mode == .typing && isEditorFocused) ? 8 : 10)
                            .animation(Self.chromeToggleAnimation(hiding: !scrubberDecision.isVisible), value: scrubberDecision.isVisible)
                            .offset(y: panelShown || reduceMotion ? 0 : 48)
                            .opacity(panelShown ? 1 : 0)
                            .opacity(dragFadeOpacity)
                        }
                        .frame(width: overlayProxy.size.width, height: overlayProxy.size.height, alignment: .bottom)
                        .background(alignment: .bottom) {
                            bottomLegibilityScrim(opacity: panelShown ? dragFadeOpacity : 0)
                        }
                    }
                    .opacity(fullscreen ? 0 : 1)
                    .allowsHitTesting(!fullscreen && zoomChromeOpacity > 0.5)
                    .animation(
                        Self.chromeToggleAnimation(hiding: fullscreen),
                        value: fullscreen
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if zoomSession == nil {
                    WritingWindowTouchObserver { provider in
                        liveGestureProviders.hasMultipleTouches = provider
                    }
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            refreshWindowMetrics()
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if isEditingVoiceTranscript {
                    Spacer()
                    Button(String(localized: "Done", table: "Voice")) {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                    .accessibilityIdentifier("writing.voice.editDone")
                }
            }
        }
        .statusBarHidden(fullscreen)
        .phoneInteractivePopEnabled()
        .tint(Paper.accent)
        .phoneFeedback(.memorySent, trigger: sentPlaneTrigger)
        .phoneFeedback(.closeThreshold, crossed: crossedCloseThreshold)
        .onAppear {
            isDismissing = false
            pendingSendAfterCircleCreate = false
            didSendDailyQuickSend = false
            quickSendErrorMessage = nil
            refreshWindowMetrics()
            if lockedPagingScope == nil {
                lockedPagingScope = WritingPagingScope.resolve(tab: router.tab, path: router.rootPath)
            }
            configureIfNeeded(photo: activeLibraryPhoto, deckPhoto: activeDeckPhoto)
            showRecentWordsIfPhotoLeft()
            syncZoomSessionState()
        }
        .onChange(of: photoID) { (_: String, updated: String) in
            let canonical: String = localDeck != nil ? updated : shelf.primaryPhotoID(for: updated)
            if currentPhotoID != nil, activePhotoID != canonical {
                hasConsumedInitialWriteEntry = false
                switchToPhoto(canonical, consumeInitialWriteEntry: false)
            }
        }
        .onChange(of: activeLibraryPhoto?.id) {
            configureIfNeeded(photo: activeLibraryPhoto, deckPhoto: activeDeckPhoto)
            showRecentWordsIfPhotoLeft()
            syncZoomSessionState()
        }
        .onChange(of: isEditorFocused) { (wasFocused: Bool, focused: Bool) in
            if focused {
                if isChromeHidden {
                    isChromeHidden = false
                }
                if isPhotoZoomed {
                    isPhotoZoomed = false
        quickSendErrorMessage = nil
                    zoomResetToken += 1
                }
            } else if wasFocused && !isBoxSetAside && !isShowingExpandedEditor && !isShowingQuickSendModal && !isDismissing {
                commitWritingIfNeeded(settleToReading: true, fieldClosed: true)
            }
            syncZoomSessionState()
        }
        .modifier(pageStateChanges)
        .onChange(of: isShowingExpandedEditor) { (wasShowing: Bool, isShowing: Bool) in
            if wasShowing && !isShowing {
                commitWritingIfNeeded(settleToReading: true, fieldClosed: true)
            }
            syncZoomSessionState()
        }
        .onDisappear {
            isScrubbingFilmstrip = false
            videoController.stop()
            livePhotoLoader.stop()
            actions.finishVoiceRecordingIfActive()
            actions.stopVoicePlayback()
            if !didSendDailyQuickSend {
                commitWritingIfNeeded(settleToReading: false)
            }
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            switch phase {
            case .inactive:
                videoController.pause()
                if isLocalOnlyPhoto, let deckPhoto = activeDeckPhoto {
                    flushLocalDraftIfDirty(for: deckPhoto, stage: .pause, markSavedIndicator: false)
                } else if !isCurrentlyAnsweringBlindBox {
                    actions.saveDraft(for: ownWritingTargetID)
                }
            case .background:
                videoController.pause()
                actions.handleVoiceSceneBackground()
                if !isCurrentlyAnsweringBlindBox { commitForBackground() }
            case .active:
                break
            @unknown default:
                break
            }
        }
        .onChange(of: DraftSavedToken(photoID: writingTargetID, count: actions.draftSavedCount[writingTargetID] ?? 0)) { (old: DraftSavedToken, new: DraftSavedToken) in
            if WritingAutosavePolicy.didSaveDraftForSamePhoto(
                previousPhotoID: old.photoID,
                previousCount: old.count,
                currentPhotoID: new.photoID,
                currentCount: new.count
            ) {
                withAnimation(Motion.fadeIn) {
                    draftHasUnsavedEdits = false
                    hasSavedDraftInSitting = true
                }
            }
        }
        .task(id: supplementaryTaskKey) {
            if let libraryID = activeLibraryPhotoID {
                await loadSupplementaryAfterTransition(for: libraryID)
            }
        }
        .task {
            await playEntrance()
        }
        .task(id: "\(activePhotoID)-\(isDailyQuickSendActive)") {
            await refreshQuickSendAndMatchFaces()
        }
        .sheet(item: $presentingVersions) { (history: WritingMemoryVersionHistory) in
            EarlierVersionsSheet(
                history: history,
                glossary: TranslationGlossary.fromAuthorNames(
                    myName: myName,
                    partnerName: partnerName,
                    personNames: people?.people.map(\.name) ?? []
                ),
                onOpenAISettings: {
                    presentingVersions = nil
                    router.showSettings()
                }
            )
        }
        .sheet(isPresented: $isShowingExpandedEditor) {
            WritingExpandedComposerSheet(text: activeDraftBinding)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $isShowingRecipientPicker) {
            RecipientPickerSheet(
                state: quickSendStateBinding,
                audience: wordsAudience,
                avatarsByRecipient: quickSendAvatars,
                onCreateCircle: {
                    isShowingRecipientPicker = false
                    pendingSendAfterCircleCreate = false
                    circleSheet = WritingCircleSheetPresentation(mode: .create(sendAfterCreating: true))
                },
                onShareExternalCard: {
                    isShowingRecipientPicker = false
                    presentExternalShareCard()
                },
                onConfirm: {
                    let shouldSend = WritingQuickSendActions.shouldSendOnPickerConfirm(state: resolvedQuickSendState)
                    isShowingRecipientPicker = false
                    if shouldSend {
                        Task { @MainActor in
                            await Task.yield()
                            triggerQuickSend(fromSheet: true)
                        }
                    }
                },
                onClose: { isShowingRecipientPicker = false }
            )
            .presentationDetents([.medium, .large])
            .onAppear { boxSittings.sheetOpened(on: isLocalOnlyPhoto ? nil : ownWritingTargetID) }
        }
        .sheet(item: $circleSheet) { presentation in
            CircleManageSheet(
                mode: presentation.mode,
                circles: daily?.quickSend?.circles ?? [],
                onCreate: { name in
                    let created = try await WritingQuickSendActions.createCircle(
                        name: name,
                        ownerDisplayName: myName,
                        quickSend: daily?.quickSend
                    )
                    syncQuickSendOptions(selecting: .circle(id: created.id))
                    pendingSendAfterCircleCreate = WritingQuickSendActions.shouldSendAfterCircleCreate(
                        mode: presentation.mode,
                        didCreate: true
                    )
                    return created
                },
                onInvite: { circleID in
                    if let invite = try await daily?.quickSend?.prepareInvitation(forCircleID: circleID), let provider = invite.itemProvider {
                        circleSheet = nil
                        externalShareItems = [provider]
                    }
                },
                onRemoveMember: { accountID, circleID in try await daily?.quickSend?.removeMember(accountID: accountID, fromCircleID: circleID) },
                onLeave: { circleID in try await daily?.quickSend?.leaveCircle(id: circleID); syncQuickSendOptions() },
                onDissolve: { circleID in try await daily?.quickSend?.dissolveCircle(id: circleID); syncQuickSendOptions() },
                onClose: {
                    let shouldSend = pendingSendAfterCircleCreate
                    pendingSendAfterCircleCreate = false
                    circleSheet = nil
                    if shouldSend {
                        Task { @MainActor in
                            await Task.yield()
                            triggerQuickSend(fromSheet: true)
                        }
                    }
                }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Binding(get: { externalShareItems != nil }, set: { if !$0 { externalShareItems = nil } })) {
            if let items = externalShareItems {
                WritingExternalShareSheet(items: items) { externalShareItems = nil }
            }
        }
        .sheet(isPresented: $isShowingPostcard) {
            if let photo = activeLibraryPhoto {
                let memories = orderedMemories(for: photo, localDeckPhoto: activeDeckPhoto)
                PhonePostcardSheet(
                    photoID: photo.id,
                    date: photo.date,
                    placeName: photo.placeHint,
                    initialMessage: PhoneWritingBlindBoxSupport.postcardInitialMessage(from: memories)
                )
                .presentationDetents([.fraction(0.75), .large])
            }
        }
    }

    // MARK: Fixed-Viewport 120Hz Media Stage & UIKit Pager

    private func photoStageVerticalOffset(
        activeID: String,
        viewportSize: CGSize,
        fullscreen: Bool,
        isScrubberVisible: Bool,
        zoomChromeOpacity: Double
    ) -> CGFloat {
        let topClearance: CGFloat = fixedSafeTop + PhoneMetrics.control + 16
        let isTypingKeyboardUp: Bool = mode == .typing && isEditorFocused
        if isTypingKeyboardUp {
            return CGFloat(
                WritingComposerMetrics.typingPhotoVerticalOffset(
                    windowWidth: Double(viewportSize.width),
                    windowHeight: Double(viewportSize.height),
                    imageAspectRatio: resolvedAspectRatio(for: activeID),
                    topClearance: Double(topClearance)
                )
            )
        }
        guard panelShown, !fullscreen, !isZoomed, !isDismissing, bottomOverlayHeight > 0 else {
            return 0
        }
        let videoBarExtra: CGFloat
        if mode == .reading, case .playableVideo = playbackMode {
            videoBarExtra = PhoneMetrics.control + 10
        } else {
            videoBarExtra = 0
        }
        let bottomWithScrubber: Double = ViewerScrubberPolicy.effectiveBottomOverlayHeight(
            memoryCardHeight: Double(bottomOverlayHeight),
            isScrubberVisible: isScrubberVisible
        )
        let occupiedBottom: Double = bottomWithScrubber + Double(videoBarExtra + 10 + fixedSafeBottom + 12)
        let centeredOffset: Double = WritingComposerMetrics.readingPhotoVerticalOffset(
            windowWidth: Double(viewportSize.width),
            windowHeight: Double(viewportSize.height),
            imageAspectRatio: resolvedAspectRatio(for: activeID),
            topClearance: Double(topClearance),
            bottomOverlayHeight: occupiedBottom
        )
        let weight: Double = isUsingSystemZoom ? max(0, min(1, zoomChromeOpacity)) : 1.0
        return CGFloat(centeredOffset * weight)
    }

    private func resolvedTopBarGlass(
        hasPhoto: Bool,
        activeID: String,
        viewportSize: CGSize,
        photoOffsetY: CGFloat
    ) -> PhoneGlass {
        guard hasPhoto else { return .regular }
        let topBarBottomY: Double = Double(fixedSafeTop + 8 + PhoneMetrics.control)
        let overlapsPhoto: Bool = WritingComposerMetrics.topBarOverlapsPhoto(
            windowWidth: Double(viewportSize.width),
            windowHeight: Double(viewportSize.height),
            imageAspectRatio: resolvedAspectRatio(for: activeID),
            photoOffsetY: Double(photoOffsetY),
            topBarBottomY: topBarBottomY
        )
        return overlapsPhoto ? .onPhoto : .regular
    }

    private func fixedViewportMediaStage(
        activeID: String,
        photoIDs: [String],
        activeThumbnailEdition: Int,
        viewportSize: CGSize,
        stageOffsetY: CGFloat,
        dragScale: CGFloat,
        customImageLoader: PhoneLocalPhotoImageLoader?
    ) -> some View {
        ZStack {
            PhonePhotoPagerView(
                photoIDs: photoIDs,
                activePhotoID: activeID,
                viewportSize: viewportSize,
                displayScale: displayScale,
                activeThumbnailEdition: activeThumbnailEdition,
                isScrollEnabled: !isZoomed && !isDraggingVertically && !isEditorFocused && !isScrubbingFilmstrip,
                isZoomEnabled: !isEditorFocused,
                reduceMotion: reduceMotion,
                resetZoomToken: zoomResetToken,
                isRightToLeft: layoutDirection == .rightToLeft,
                thumbnails: thumbnails,
                customImageLoader: customImageLoader,
                activePlaybackOverlay: playbackOverlay,
                restingVerticalOffset: stageOffsetY,
                knownAspectRatio: { [shelf, localDeck] pageID in
                    if let libID = localDeck?.libraryPhotoID(for: pageID, in: shelf) {
                        return shelf.aspectRatio(for: libID)
                    }
                    return shelf.aspectRatio(for: pageID)
                },
                onActivePhotoIDChange: { (nextID: String) in
                    switchToPhoto(nextID)
                },
                onBrightnessChange: { (brightness: Double?) in
                    photoBrightness = brightness
                },
                onAspectRatioChange: { (pageID: String, ratio: Double) in
                    if loadedAspectRatioByPhotoID[pageID] != ratio {
                        loadedAspectRatioByPhotoID[pageID] = ratio
                        syncZoomSessionState()
                    }
                },
                onZoomStateChange: { (zoomed: Bool) in
                    zoomSession?.isZoomed = zoomed
                    if isPhotoZoomed != zoomed {
                        isPhotoZoomed = zoomed
                    }
                },
                onZoomGestureBegan: {
                    // A second finger turns a pull-down that just started into
                    // a pinch without hiding chrome until the user zooms in.
                    if isDraggingVertically || dragTranslationY != 0 {
                        isDraggingVertically = false
                        crossedCloseThreshold = false
                        dragTranslationY = 0
                    }
                },
                onWillZoomIn: {
                    guard !isEditorFocused else { return }
                    if isDraggingVertically || dragTranslationY != 0 {
                        isDraggingVertically = false
                        crossedCloseThreshold = false
                        dragTranslationY = 0
                    }
                    guard !isChromeHidden else { return }
                    withAnimation(Self.chromeToggleAnimation(hiding: true)) {
                        isChromeHidden = true
                    }
                },
                onPinchBelowFitRelease: {
                    guard !isEditorFocused, isChromeHidden else { return }
                    withAnimation(Self.chromeToggleAnimation(hiding: false)) {
                        isChromeHidden = false
                    }
                },
                onSingleTap: {
                    handleBackdropSingleTap()
                },
                onPinchStateProviderReady: { provider in
                    liveGestureProviders.isPinching = provider
                    zoomSession?.isPinchingProvider = provider
                },
                onZoomStateProviderReady: { provider in
                    liveGestureProviders.isZoomed = provider
                    zoomSession?.isZoomedProvider = provider
                }
            )
            .scaleEffect(dragScale)
            .offset(y: (isUsingSystemZoom || reduceMotion) ? 0 : dragTranslationY)
            .modifier(WritingFallbackDismissGestureModifier(
                isEnabled: !isUsingSystemZoom,
                gesture: verticalDismissGesture(containerSize: viewportSize)
            ))

            if videoController.isLoading {
                WaitingIndicator(
                    explanation: videoController.isDownloadingFromICloud
                        ? String(localized: "Getting the original from iCloud")
                        : nil
                )
                .allowsHitTesting(false)
            }
        }
        .frame(width: viewportSize.width, height: viewportSize.height)
    }

    /// The active page's playing video or Live Photo, which the zoom
    /// container shows inside its zoomed layer.
    private var playbackOverlay: AnyView? {
        switch playbackMode {
        case .playableVideo:
            guard let player = videoController.player else { return nil }
            return AnyView(PhoneVideoPlayerLayerView(player: player))
        case .playableLivePhoto:
            guard let livePhoto = livePhotoLoader.livePhoto else { return nil }
            return AnyView(
                PhoneLivePhotoPlayerView(
                    livePhoto: livePhoto,
                    isMuted: PhoneMediaAudioSessionController.defaultIsMuted,
                    playTrigger: livePhotoPlayTrigger,
                    onPlaybackChange: { (playing: Bool) in
                        isLivePhotoPlaying = playing
                    }
                )
            )
        case .stillPhoto, .previewOnlyVideo:
            return nil
        }
    }

    private func videoControlsBar(dragFadeOpacity: Double) -> some View {
        let fallbackDuration: Double = playbackInfo?.duration ?? 0
        let effectiveDuration: Double = videoController.duration > 0 ? videoController.duration : fallbackDuration
        return PhoneVideoControlsBar(
            isPlaying: videoController.isPlaying,
            isMuted: videoController.isMuted,
            durationText: PhoneMediaDurationFormat.text(for: effectiveDuration > 0 ? effectiveDuration : nil),
            currentTime: videoController.currentTime,
            duration: effectiveDuration,
            onTogglePlayPause: { videoController.togglePlayPause() },
            onToggleMute: { videoController.toggleMute() },
            onBeginScrubbing: { videoController.beginScrubbing() },
            onScrub: { (seconds: Double) in
                videoController.scrub(to: seconds, fallbackDuration: fallbackDuration)
            },
            onEndScrubbing: { (seconds: Double) in
                videoController.endScrubbing(at: seconds, fallbackDuration: fallbackDuration)
            }
        )
        .padding(.horizontal, PhoneMetrics.screenInset)
        .opacity(dragFadeOpacity)
    }

    private func resolvedPlaybackInfo(for pageID: String) -> PhoneMediaPlaybackInfo? {
        if let localDeck {
            if let libID = localDeck.libraryPhotoID(for: pageID, in: shelf) {
                return actions.mediaPlaybackInfo(for: libID)
            }
            if let deckPhoto = localDeck.photo(for: pageID) {
                return localDeck.playbackInfo(for: deckPhoto)
            }
            return nil
        }
        return actions.mediaPlaybackInfo(for: pageID)
    }

    private func resolveMediaPlayback(for id: String, screenSize: CGSize) async {
        videoController.stop()
        livePhotoLoader.stop()
        actions.finishVoiceRecordingIfActive()
        actions.stopVoicePlayback()
        isLivePhotoPlaying = false

        await TransitionFreezeGate.shared.waitUntilSettled()
        guard !Task.isCancelled, activePhotoID == id else { return }

        let info: PhoneMediaPlaybackInfo? = resolvedPlaybackInfo(for: id)
        playbackInfo = info
        let localID: String?
        if let info, info.isVideo || info.isLivePhoto {
            localID = await actions.resolveLocalPhotosAssetIdentifier(for: info)
        } else {
            localID = nil
        }
        guard !Task.isCancelled, activePhotoID == id else { return }

        let resolved: PhoneMediaPlaybackMode = PhoneMediaPlaybackMode.resolve(
            info: info,
            resolvedLocalIdentifier: localID
        )
        playbackMode = resolved

        switch resolved {
        case .playableVideo(let assetLocalID):
            if mode == .reading {
                videoController.loadAndPlay(localIdentifier: assetLocalID)
            }
        case .playableLivePhoto(let assetLocalID):
            let longEdge: Int = PhoneThumbnails.quantizedScreenLongEdge(for: screenSize, scale: displayScale)
            livePhotoLoader.load(
                localIdentifier: assetLocalID,
                targetSize: CGSize(width: max(1, longEdge), height: max(1, longEdge))
            )
        case .stillPhoto, .previewOnlyVideo:
            break
        }
    }

    private func prewarmAdjacentPhotos(
        around activeID: String,
        in photoIDs: [String],
        longEdgePixels: Int,
        customImageLoader: PhoneLocalPhotoImageLoader?
    ) async {
        guard longEdgePixels > 0 else { return }
        let neighbors: [String] = WritingComposerMetrics.neighborPrefetchIDs(
            around: activeID,
            in: photoIDs,
            radius: 1
        )
        guard !neighbors.isEmpty else { return }
        await TransitionFreezeGate.shared.waitUntilSettled()
        guard !Task.isCancelled, activePhotoID == activeID else { return }
        if let customImageLoader {
            await customImageLoader.prefetch(neighbors, longEdgePixels)
        } else {
            await thumbnails.prefetch(photoIDs: neighbors, longEdgePixels: longEdgePixels)
        }
    }

    private func loadSupplementaryAfterTransition(for id: String) async {
        await TransitionFreezeGate.shared.waitUntilSettled()
        guard !Task.isCancelled else { return }
        let merged: WritingSupplementaryData = Self.mergedSupplementary(
            primaryID: id,
            counterpartIDs: shelf.counterpartIDs(for: id),
            lookup: writingSupplementary
        )
        guard !Task.isCancelled else { return }
        supplementaryByPhotoID[id] = merged
    }

    // MARK: Top glass controls

    private func topBar(isFavorite: Bool, hasPhoto: Bool, showsFavorite: Bool, showsPostcard: Bool = false, glass: PhoneGlass) -> some View {
        let showBackImmediately: Bool = !hasPhoto && shelf.isBuilt
        return HStack(spacing: 12) {
            PhoneGlassButton("Back", symbol: "chevron.backward", glass: glass, iconOnly: true) {
                isDismissing = true
                videoController.stop()
                livePhotoLoader.stop()
                commitWritingIfNeeded(settleToReading: false)
                dismiss()
            }
            .accessibilityIdentifier("writing.back")
            .scaleEffect(backShown || showBackImmediately || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
            .opacity(backShown || showBackImmediately ? 1 : 0)

            Spacer(minLength: 0)

            if hasPhoto, mode == .reading {
                mediaStatusPill(glass: glass)
                    .opacity(backShown ? 1 : 0)
            }

            Spacer(minLength: 0)

            if hasPhoto, isDailyQuickSendActive && mode == .typing {
                RecipientSendControl(
                    mode: resolvedQuickSendState.controlMode,
                    audience: wordsAudience,
                    avatarsByRecipient: quickSendAvatars,
                    onOpenPicker: {
                        quickSendErrorMessage = nil
                        isShowingRecipientPicker = true
                        isEditorFocused = false
                    },
                    onRemoveAutoChip: { recipient in
                        var updated = resolvedQuickSendState
                        updated.removeAutoSelectedChip(recipient)
                        quickSendManualFlag.setManual(true)
                        quickSendState = updated
                    },
                    onSend: { triggerQuickSend() }
                )
                .scaleEffect(trailingShown || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
                .opacity(trailingShown ? 1 : 0)
            } else if hasPhoto, showsFavorite {
                trailingControl(isFavorite: isFavorite, showsPostcard: showsPostcard, glass: glass)
                    .scaleEffect(trailingShown || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
                    .opacity(trailingShown ? 1 : 0)
            }
        }
    }

    @ViewBuilder
    private func mediaStatusPill(glass: PhoneGlass) -> some View {
        switch playbackMode {
        case .previewOnlyVideo:
            PhoneVideoPreviewOnlyPill(glass: glass)
        case .playableLivePhoto:
            PhoneLivePhotoBadgeButton(isPlaying: isLivePhotoPlaying, glass: glass) {
                livePhotoPlayTrigger += 1
            }
        case .playableVideo, .stillPhoto:
            EmptyView()
        }
    }

    private var unavailablePhotoState: some View {
        let recoverableDraft: String = actions.memoryText(for: ownWritingTargetID).trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            VStack(spacing: 16) {
                PaperEmptyState(
                    symbol: "photo",
                    title: String(localized: "The photo could not be loaded.")
                ) {
                    PhoneActionButton("Back", kind: .plain, size: .small) {
                        isDismissing = true
                        commitWritingIfNeeded(settleToReading: false)
                        dismiss()
                    }
                    .accessibilityIdentifier("writing.unavailable.back")
                }

                if !recoverableDraft.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Your memory of this photo")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Paper.muted)
                            Spacer(minLength: 8)
                            ShareLink(item: recoverableDraft) {
                                Label("Share", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Paper.accent)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("writing.unavailable.shareDraft")
                        }
                        Text(verbatim: recoverableDraft)
                            .font(PaperType.memory)
                            .foregroundStyle(Paper.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("writing.unavailable.draft")
                    }
                    .padding(16)
                    .background(
                        Paper.well,
                        in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
                    )
                    .padding(.horizontal, PhoneMetrics.screenInset)
                }
            }
            .padding(.vertical, 24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.unavailable")
    }

    @ViewBuilder
    private func trailingControl(isFavorite: Bool, showsPostcard: Bool, glass: PhoneGlass) -> some View {
        let favoriteKey: LocalizedStringKey = isFavorite ? "Unfavorite" : "Favorite"
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                PhoneGlassButton(
                    favoriteKey,
                    symbol: isFavorite ? "heart.fill" : "heart",
                    glass: glass,
                    iconOnly: true
                ) {
                    toggleFavorite()
                }
                .scaleEffect(favoritePulse && !reduceMotion ? 1.15 : 1)
                .accessibilityIdentifier("writing.favorite")
                .accessibilityAddTraits(isFavorite ? .isSelected : [])

                if showsPostcard {
                    Menu {
                        Button { isShowingPostcard = true } label: {
                            Label { Text("Make Postcard…", tableName: "Review") } icon: { Image(systemName: "photo.artframe") }
                        }
                        .accessibilityIdentifier("writing.more.postcard")
                    } label: {
                        Image(systemName: "ellipsis")
                            .imageScale(.large).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .font(.subheadline.weight(.semibold)).foregroundStyle(glass.foreground)
                            .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control).contentShape(Capsule())
                    }
                    .glassEffect(glass.glass(interactive: true), in: Capsule())
                    .accessibilityLabel("More").accessibilityIdentifier("writing.more")
                }
            }
        }
    }

    // MARK: Floating Bottom Overlay (Claude 1→6 Line Capsule & Reading Card)

    private func bottomLegibilityScrim(opacity: Double) -> some View {
        let scrimColor: Color = colorScheme == .dark
            ? Paper.shadow.opacity(0.32)
            : Paper.canvas.opacity(0.45)
        return LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: scrimColor, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: 200)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
        .opacity(opacity)
    }

    @ViewBuilder
    private func floatingBottomOverlay(
        photo: TimelineItemSnapshot,
        memories: [WritingMemoryItem],
        screenHeight: CGFloat,
        availableOverlayHeight: CGFloat
    ) -> some View {
        let currentID: String = activeLibraryPhotoID ?? activePhotoID
        let writingTargetID: String = ownWritingTargetID
        // Pure O(1) RAM read — NEVER runs synchronous SwiftData queries in body!
        let supplementary: WritingSupplementaryData = supplementaryByPhotoID[currentID]
            ?? actions.cachedWritingSupplementary(for: currentID)
            ?? .empty
        let fix: PhotoNoteService.PlaceFix? = actions.placeFix(for: writingTargetID) ?? actions.placeFix(for: currentID)
        let placeState: WritingPlaceBannerState = WritingAIStateLayout.placeState(
            photoID: currentID,
            basePlace: photo.placeHint,
            placeFixNoteID: fix?.noteID,
            placeFixWrittenName: fix?.writtenName,
            correctedFromOverride: supplementary.correctedFrom,
            description: supplementary.placeDescription
        )
        let isOrganizing: Bool = actions.isOrganizingMemory(for: writingTargetID) || actions.isOrganizingMemory(for: currentID)
        // As while typing: an old failure's Retry would send words that wait.
        let aiFailure: AIFailure? = actions.hasWordsWaitingForAI(for: writingTargetID)
            ? nil : actions.aiFailure(for: writingTargetID) ?? actions.aiFailure(for: currentID)
        let aiOrganizedCount: Int = max(
            actions.aiOrganizedCount(for: writingTargetID),
            actions.aiOrganizedCount(for: currentID)
        )
        let aiLastOrganizedAt: Date? = actions.aiLastOrganizedAt(for: writingTargetID)
            ?? actions.aiLastOrganizedAt(for: currentID)
        let aiStatusMark: WritingAIStatusMarkState = WritingAIStateLayout.statusMark(
            aiEnabled: aiEnabled,
            isOrganizing: isOrganizing,
            organizedCount: aiOrganizedCount,
            acknowledgedOrganizedCount: acknowledgedOrganizedCount,
            failure: aiFailure
        )
        let dateText: String = photo.date?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? ""
        let activeWeatherRequest: WeatherRequest? = WritingWeatherSupport.request(for: photo)
        let activeDayWeather: DayWeatherSnapshot? = {
            _ = weatherSettingsToken
            return WritingWeatherSupport.visibleSnapshot(
                for: photo,
                request: activeWeatherRequest,
                isEnabled: isWeatherEnabled,
                cachedLookup: { resolvedWeatherService.cachedWeather(for: $0) },
                loadedByPhotoID: dayWeatherByPhotoID
            )
        }()
        let arrival: CommentsNotificationArrival? = mode == .reading
            ? CommentsArrivalResolver.notificationArrival(
                photo: photo,
                openedMemoryID: activeMemoryID,
                router: router,
                actions: actions
            )
            : nil

        let ritual = PhoneWritingRitualState.resolve(
            photo: photo, writingTargetID: writingTargetID, actions: actions,
            sharing: status.facts.sharing, sharedChapterIDs: shelf.sharedChapterIDs,
            photoTripID: photo.tripID ?? shelf.chapterID(containingPhoto: photo.id),
            isWritingOwnMemory: mode == .typing
        )

        Group {
            switch mode {
            case .typing:
                claudeFloatingComposerCapsule(
                    placeState: placeState,
                    dateText: dateText,
                    aiStatusMark: aiStatusMark,
                    aiLastOrganizedAt: aiLastOrganizedAt,
                    availableOverlayHeight: availableOverlayHeight,
                    ritual: ritual,
                    audienceLine: audienceLine(for: photo, isWaitingForPartner: ritual.isWaitingForPartner)
                )
            case .reading:
                floatingReadingCard(
                    placeState: placeState,
                    dateText: dateText,
                    dayWeather: activeDayWeather,
                    memories: memories,
                    arrival: arrival,
                    aiStatusMark: aiStatusMark,
                    aiLastOrganizedAt: aiLastOrganizedAt,
                    versionsByMemoryID: supplementary.versionsByMemoryID,
                    screenHeight: screenHeight,
                    ritual: ritual,
                    audienceLine: audienceLine(for: photo, isWaitingForPartner: ritual.isWaitingForPartner)
                )
            }
        }
        .task(id: CommentsArrivalResolver.taskKey(photoID: currentID, arrival: arrival)) {
            await focusNotificationArrivalIfNeeded(arrival)
        }
        .task(id: WeatherTaskKey(photoID: currentID, request: activeWeatherRequest, settingsToken: weatherSettingsToken)) {
            guard isWeatherEnabled else {
                if !dayWeatherByPhotoID.isEmpty {
                    dayWeatherByPhotoID.removeAll()
                }
                return
            }
            guard let request = activeWeatherRequest else {
                WritingWeatherSupport.applyFetchedResult(nil, for: currentID, in: &dayWeatherByPhotoID)
                return
            }
            let service = resolvedWeatherService
            if let cached = service.cachedWeather(for: request) {
                if dayWeatherByPhotoID[currentID] != cached {
                    dayWeatherByPhotoID[currentID] = cached
                }
                return
            }
            await TransitionFreezeGate.shared.waitUntilSettled()
            guard !Task.isCancelled, isWeatherEnabled else { return }
            let fetched = await service.weather(for: request)
            guard !Task.isCancelled, isWeatherEnabled else { return }
            WritingWeatherSupport.applyFetchedResult(fetched, for: currentID, in: &dayWeatherByPhotoID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .weatherSettingsDidChange)) { _ in
            weatherSettingsToken &+= 1
            if !isWeatherEnabled {
                dayWeatherByPhotoID.removeAll()
            }
        }
        .animation(skipNextPlaceAnimation ? nil : Motion.fadeIn, value: aiStatusMark)
        .animation(skipNextPlaceAnimation ? nil : Motion.fadeIn, value: placeState.displayedPlace)
    }

    @ViewBuilder
    private func floatingLocalBottomOverlay(
        localPhoto: RecentLocalPhoto,
        memories: [WritingMemoryItem],
        screenHeight: CGFloat,
        availableOverlayHeight: CGFloat
    ) -> some View {
        let placeState: WritingPlaceBannerState = WritingAIStateLayout.placeState(
            photoID: localPhoto.id,
            basePlace: nil,
            placeFixNoteID: nil,
            placeFixWrittenName: nil,
            correctedFromOverride: nil,
            description: nil
        )
        let dateText: String = localPhoto.date?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? ""
        let notImportedHint: String? = RecentNotImportedHintPolicy.shouldShow(isImportedToLibrary: false)
            ? RecentNotImportedHintPolicy.message
            : nil
        switch mode {
        case .typing:
            claudeFloatingComposerCapsule(
                placeState: placeState,
                dateText: dateText,
                aiStatusMark: .hidden,
                aiLastOrganizedAt: nil,
                availableOverlayHeight: availableOverlayHeight,
                notImportedHint: notImportedHint
            )
        case .reading:
            floatingReadingCard(
                placeState: placeState,
                dateText: dateText,
                dayWeather: nil,
                memories: memories,
                arrival: nil,
                aiStatusMark: .hidden,
                aiLastOrganizedAt: nil,
                versionsByMemoryID: [:],
                screenHeight: screenHeight,
                notImportedHint: notImportedHint
            )
        }
    }

    private func notImportedFootnote(_ message: String) -> some View {
        PaperStatus(.info, message)
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Paper.accent.opacity(0.08),
                in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
            )
            .accessibilityIdentifier("recent.localPhoto.notImportedHint")
    }

    // MARK: State A — Claude-Style 1→6 Line Floating Capsule (B1, N4, Item 106 Option 1)

    private var showsDraftSaved: Bool {
        hasSavedDraftInSitting && !draftHasUnsavedEdits
    }

    private var activeDraftBinding: Binding<String> {
        guard isLocalOnlyPhoto, let deckPhoto = activeDeckPhoto else {
            return draftBinding
        }
        return Binding(
            get: { localDraftText },
            set: { (newText: String) in
                guard newText != localDraftText else { return }
                localDraftText = newText
                localSittingPhotoID = deckPhoto.id
                boxSittings.startAnew()
                draftHasUnsavedEdits = true
                localDeck?.typingContinued(for: deckPhoto)
                scheduleLocalAutosave(for: deckPhoto)
            }
        )
    }

    private var isCurrentlyAnsweringBlindBox: Bool {
        PhoneCoupleRitualPolicy.isEnabled && activeLibraryPhoto.map {
            PhoneCoupleRitualPolicy.isAnsweringBlindBox(for: $0, savedOwnMemoryText: actions.savedOwnMemoryText(for: ownWritingTargetID), enabled: true)
        } == true
    }

    private var draftBinding: Binding<String> {
        let targetID: String = ownWritingTargetID
        return Binding(
            get: { actions.memoryText(for: targetID) },
            set: { (newText: String) in
                guard newText != actions.memoryText(for: targetID) else { return }
                draftHasUnsavedEdits = true
                boxSittings.typed(on: targetID)
                actions.updateDraft(newText, for: targetID, deferAutosave: isCurrentlyAnsweringBlindBox)
            }
        )
    }

    private func claudeFloatingComposerCapsule(
        placeState: WritingPlaceBannerState,
        dateText: String,
        aiStatusMark: WritingAIStatusMarkState,
        aiLastOrganizedAt: Date?,
        availableOverlayHeight: CGFloat,
        notImportedHint: String? = nil,
        ritual: PhoneWritingRitualState = .disabled,
        audienceLine: PhotoAudienceLine? = nil
    ) -> some View {
        let capsuleShape = RoundedRectangle(cornerRadius: PhoneRadius.group, style: .continuous)
        let inputWellShape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        let tintOpacity: Double = colorScheme == .dark ? 0.78 : 0.84
        let overlayTopBarClearance: CGFloat = PhoneMetrics.control + 24
        let maxCapsuleHeight: CGFloat = CGFloat(
            WritingComposerMetrics.typingOverlayMaxHeight(
                availableAboveKeyboard: Double(availableOverlayHeight),
                topClearance: Double(overlayTopBarClearance)
            )
        )

        let placeRow = WritingPlaceMetadataRow(
            placeState: placeState,
            dateText: dateText,
            isShowingDescription: false,
            skipPlaceAnimation: skipNextPlaceAnimation,
            badgeNamespace: aiBadgeNamespace,
            onToggleDescription: togglePlaceDescription,
            onUndoPlaceFix: undoAI
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        let statusMark = Group {
            if showsDraftSaved {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                    Text("Draft saved")
                }
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("writing.draftSaved")
                .transition(.opacity)
            } else {
                WritingAIStatusMark(
                    state: aiStatusMark,
                    lastOrganizedAt: aiLastOrganizedAt
                )
            }
        }
        let expandButton = CompactInlineHitArea(visualMinHeight: 28, alignment: .center) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption.weight(.semibold))
                .frame(width: 28, height: 28)
        } control: {
            Button {
                isShowingExpandedEditor = true
                isEditorFocused = false
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand editor")
            .accessibilityIdentifier("writing.composer.expand")
        }

        let capsuleContent = VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                // Beside the status, large text leaves the place only a few letters a line.
                placeRow
                HStack(alignment: .center, spacing: 8) {
                    Spacer(minLength: 0)
                    statusMark
                    expandButton
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    placeRow
                    statusMark
                    expandButton
                }
            }

            if let audienceLine { audienceLine }

            let editorField = TextField(ritual.isAnsweringBlindBox ? PhoneCoupleRitualPolicy.answerBlindBoxPrompt : String(localized: "Write a memory…"), text: activeDraftBinding, axis: .vertical)
                .textFieldStyle(.plain)
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .tint(Paper.accent)
                .lineLimit(WritingComposerMetrics.lineLimitRange)
                .focused($isEditorFocused)
                .accessibilityIdentifier("writing.editor")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background {
                    inputWellShape
                        .fill(Paper.canvas.opacity(colorScheme == .dark ? 0.55 : 0.72))
                        .onTapGesture {
                            isEditorFocused = true
                        }
                }
                .overlay(
                    inputWellShape.strokeBorder(
                        Paper.ink.opacity(0.08),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
                )
            Group {
                if actions.isVoiceMemoriesEnabled && !isLocalOnlyPhoto {
                    PhoneVoiceRecorderControl(photoID: ownWritingTargetID, onWillStartRecording: {
                        isEditorFocused = false; videoController.pause()
                    }) { editorField }
                } else {
                    editorField
                }
            }
            .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                proxy.size.height
            } action: { (height: CGFloat) in
                typingFieldHeight = height
            }
            .id(Self.typingFieldID)

            if ritual.isAnsweringBlindBox {
                if !activeDraftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    PhoneRevealTogetherOpenButton(photoID: ownWritingTargetID) {
                        isEditorFocused = false
                        keepUnsentWords()
                        commitWritingIfNeeded(settleToReading: true)
                    }
                }
            } else if ritual.showsRevealTogetherToggle {
                let targetID = ownWritingTargetID
                PhoneRevealTogetherToggleRow(photoID: targetID, isOn: actions.isOwnMemorySealed(for: targetID)) {
                    actions.setOwnMemorySealed(!actions.isOwnMemorySealed(for: targetID), for: targetID)
                }
            }

            if let notImportedHint {
                notImportedFootnote(notImportedHint)
            }

            if isDailyQuickSendActive {
                WritingQuickSendHintBar(
                    state: resolvedQuickSendState,
                    errorMessage: quickSendErrorMessage
                )
            }

            if case .failed(let reason) = aiStatusMark,
               WritingAIStateLayout.showsFailureRowInTyping(
                hasUncommittedEdits: draftHasUnsavedEdits || actions.hasUncommittedEdits(for: ownWritingTargetID)
               ) {
                WritingAIFailureRow(
                    reason: reason,
                    onRetry: retryAI,
                    onOpenSettings: { router.showSettings() }
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)

        // One text field for every height. Choosing between a plain and a
        // scrolling copy (`ViewThatFits`) swaps the field when the box outgrows
        // its room; that drops the keyboard, and losing it saves the words.
        // The box scrolls only when it holds more than fits above the keyboard.
        // Worked out here, not kept: a box that fades out must not change this
        // for the one that replaces it.
        let overflows: Bool = typingContentHeight > maxCapsuleHeight + 0.5
        return CappedHeightLayout(maxHeight: maxCapsuleHeight) {
            ScrollViewReader { (reader: ScrollViewProxy) in
                ScrollView(.vertical, showsIndicators: false) {
                    capsuleContent
                        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                            proxy.size.height
                        } action: { (height: CGFloat) in
                            typingContentHeight = height
                        }
                }
                .onDisappear { typesAtTheEnd = true }
                .scrollBounceBehavior(.basedOnSize)
                // While everything fits, a downward drag belongs to the gesture
                // that puts the keyboard away, and nothing is cut at the edge.
                .scrollDisabled(!overflows)
                .scrollClipDisabled(!overflows)
                // Reading back must not end the writing: that saves the words.
                .scrollDismissesKeyboard(.never)
                // "Draft saved" makes the top taller; the words stay where they are.
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                // The keyboard, or a button below the first words, takes room
                // from the words: bring them back into sight.
                .onScrollGeometryChange(for: CGFloat.self) { (geometry: ScrollGeometry) -> CGFloat in
                    geometry.containerSize.height
                } action: { (_: CGFloat, _: CGFloat) in
                    showTypingEnd(reader)
                }
                // A full box no longer grows: follow the words themselves, and
                // once more when a new line has its height.
                .onChange(of: activeDraftBinding.wrappedValue) { (old: String, new: String) in
                    typesAtTheEnd = WritingComposerMetrics.changedAtTheEnd(from: old, to: new)
                    showTypingEnd(reader)
                }
                .onChange(of: typingFieldHeight) { showTypingEnd(reader) }
            }
        }
        .glassEffect(.regular.tint(Paper.raised.opacity(tintOpacity)), in: capsuleShape)
        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
            proxy.size.height
        } action: { (measuredHeight: CGFloat) in
            if abs(measuredHeight - bottomOverlayHeight) > 0.5 {
                bottomOverlayHeight = measuredHeight
            }
        }
        .overlay(
            capsuleShape.strokeBorder(
                Paper.ink.opacity(colorScheme == .dark ? 0.10 : 0.06),
                lineWidth: 0.5
            )
            .allowsHitTesting(false)
        )
        .simultaneousGesture(capsuleKeyboardDismissGesture(boxScrolls: overflows))
        .onAppear {
            if pendingFocusOnTypingAppear {
                pendingFocusOnTypingAppear = false
                isEditorFocused = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.panel.typing")
    }

    /// Someone who corrects a word further up keeps their place.
    private func showTypingEnd(_ reader: ScrollViewProxy) {
        guard isEditorFocused, typesAtTheEnd else { return }
        reader.scrollTo(Self.typingFieldID, anchor: .bottom)
    }

    private func capsuleKeyboardDismissGesture(boxScrolls: Bool) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onEnded { (value: DragGesture.Value) in
                // A box that scrolls uses the drag for scrolling.
                guard isEditorFocused, !boxScrolls else { return }
                let absX: CGFloat = abs(value.translation.width)
                let absY: CGFloat = abs(value.translation.height)
                guard absY > absX,
                      WritingComposerMetrics.shouldDismissKeyboard(
                        translationY: Double(value.translation.height),
                        velocityY: Double(value.velocity.height)
                      ) else {
                    return
                }
                isEditorFocused = false
            }
    }

    // MARK: State B — Floating Reading Card (B2, B3, C10)

    private func floatingReadingCard(
        placeState: WritingPlaceBannerState,
        dateText: String,
        dayWeather: DayWeatherSnapshot?,
        memories: [WritingMemoryItem],
        arrival: CommentsNotificationArrival?,
        aiStatusMark: WritingAIStatusMarkState,
        aiLastOrganizedAt: Date?,
        versionsByMemoryID: [String: WritingMemoryVersionHistory],
        screenHeight: CGFloat,
        notImportedHint: String? = nil,
        ritual: PhoneWritingRitualState = .disabled,
        audienceLine: PhotoAudienceLine? = nil
    ) -> some View {
        let maxHeight: CGFloat = CGFloat(
            WritingComposerMetrics.readingOverlayMaxHeight(
                screenHeight: Double(screenHeight),
                isShowingPlaceDescription: isShowingPlaceDescription,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        let metadataRow = WritingPlaceMetadataRow(
            placeState: placeState, dateText: dateText, dayWeather: dayWeather, isShowingDescription: isShowingPlaceDescription,
            skipPlaceAnimation: skipNextPlaceAnimation, badgeNamespace: aiBadgeNamespace, onToggleDescription: togglePlaceDescription, onUndoPlaceFix: undoAI
        )
        let content = VStack(alignment: .leading, spacing: 10) {
            if ritual.showsOpenedTogether {
                HStack(alignment: .firstTextBaseline, spacing: 8) { metadataRow; Spacer(minLength: 4); PhoneOpenedTogetherBadge(itemID: activeLibraryPhotoID ?? activePhotoID) }
            } else { metadataRow }

            if let audienceLine { audienceLine }

            if isShowingPlaceDescription, let description = placeState.description {
                WritingPlaceDescriptionCard(
                    description: description,
                    onUndo: undoAI
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }

            readingStack(
                memories: memories,
                coarsePlaceName: placeState.displayedPlace,
                arrival: arrival,
                aiStatusMark: aiStatusMark,
                aiLastOrganizedAt: aiLastOrganizedAt,
                versionsByMemoryID: versionsByMemoryID,
                ritual: ritual
            )

            if let notImportedHint {
                notImportedFootnote(notImportedHint)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
            proxy.size.height
        } action: { (measuredHeight: CGFloat) in
            if abs(measuredHeight - readingContentHeight) > 0.5 {
                readingContentHeight = measuredHeight
            }
        }

        let maxScrollHeight: CGFloat = maxHeight > 34 ? (maxHeight - 34) : maxHeight
        let resolvedScrollHeight: CGFloat? = {
            guard readingContentHeight > 0 else { return nil }
            return maxScrollHeight > 0 ? min(readingContentHeight, maxScrollHeight) : readingContentHeight
        }()

        return ScrollView(.vertical, showsIndicators: false) {
            content
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: resolvedScrollHeight)
        .phoneGlassPanel(solid: true)
        .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
            proxy.size.height
        } action: { (measuredHeight: CGFloat) in
            if abs(measuredHeight - bottomOverlayHeight) > 0.5 {
                bottomOverlayHeight = measuredHeight
            }
        }
        .frame(maxHeight: resolvedScrollHeight == nil && maxHeight > 0 ? maxHeight : nil, alignment: .bottom)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.panel.reading")
    }

    private func readingStack(
        memories: [WritingMemoryItem],
        coarsePlaceName: String?,
        arrival: CommentsNotificationArrival?,
        aiStatusMark: WritingAIStatusMarkState,
        aiLastOrganizedAt: Date?,
        versionsByMemoryID: [String: WritingMemoryVersionHistory],
        ritual: PhoneWritingRitualState = .disabled
    ) -> some View {
        let hasOwn: Bool = memories.contains(where: \.isOwn)
        let translationGlossary: TranslationGlossary = people?.translationGlossary(
            myName: myName,
            partnerName: partnerName
        ) ?? PhoneTranslationGlossary.make(people: [], myName: myName, partnerName: partnerName)
        let pageTranslationItems: [TranslationItemInput] = PhoneWritingTranslationSupport.partnerTranslationItems(
            memories: memories,
            glossary: translationGlossary,
            commentsByMemoryID: { (id: String) in actions.comments(for: id) }
        )
        let voiceEnabled = actions.isVoiceMemoriesEnabled && !isLocalOnlyPhoto
        let targetID = ownWritingTargetID
        let masksPartnerVoice = ritual.isAnsweringBlindBox || memories.contains { !$0.isOwn && $0.isMasked }
        let visibleVoices = voiceEnabled
            ? PhoneVoiceGestureRule.visibleVoices(actions.voiceMemories(for: targetID, myName: myName, partnerName: partnerName), masksPartner: masksPartnerVoice)
            : (partner: [VoiceStripItem](), own: [VoiceStripItem]())
        let hasPartnerText = memories.contains { !$0.isOwn }
        let lastPartnerIndex = memories.lastIndex { !$0.isOwn }
        return VStack(alignment: .leading, spacing: 12) {
            if voiceEnabled, !visibleVoices.partner.isEmpty, !hasPartnerText {
                Text(verbatim: AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName))
                    .font(.caption.weight(.semibold)).foregroundStyle(Paper.partner)
                PhoneVoiceStripsList(items: visibleVoices.partner, glossary: translationGlossary)
            }
            if !memories.isEmpty {
                WritingMemoriesTranslationList(pageTranslationItems: pageTranslationItems) { firstMissingPackItemID, downloadLanguagePack in
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(memories.enumerated()), id: \.element.id) { (index: Int, item: WritingMemoryItem) in
                            if index > 0 {
                                Rectangle()
                                    .fill(Paper.line)
                                    .frame(height: 0.5)
                                    .accessibilityHidden(true)
                            }
                            memoryRow(
                                item,
                                coarsePlaceName: coarsePlaceName,
                                translationGlossary: translationGlossary,
                                firstMissingPackItemID: firstMissingPackItemID,
                                onDownloadLanguagePack: downloadLanguagePack,
                                arrival: arrival?.memoryID == item.memoryID ? arrival : nil,
                                history: versionsByMemoryID[item.memoryID],
                                aiStatusMark: item.isOwn ? aiStatusMark : .hidden,
                                aiLastOrganizedAt: item.isOwn ? aiLastOrganizedAt : nil,
                                isWaitingForPartner: item.isOwn && ritual.isWaitingForPartner
                            )
                            if voiceEnabled, index == lastPartnerIndex, !visibleVoices.partner.isEmpty {
                                PhoneVoiceStripsList(items: visibleVoices.partner, glossary: translationGlossary)
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("writing.memory")
                }
            }
            if voiceEnabled, !visibleVoices.own.isEmpty {
                if !hasOwn {
                    Text(verbatim: AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName))
                        .font(.caption.weight(.semibold)).foregroundStyle(Paper.accent)
                }
                PhoneVoiceStripsList(items: visibleVoices.own, glossary: translationGlossary) { isEditingVoiceTranscript = $0 }
            }

            if !hasOwn {
                let promptButton = Button {
                    startEditing()
                } label: {
                    Text(ritual.isAnsweringBlindBox ? PhoneCoupleRitualPolicy.answerBlindBoxPrompt : String(localized: "Write a memory…"))
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(
                            Paper.well.opacity(colorScheme == .dark ? 0.55 : 0.70),
                            in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("writing.prompt")
                if voiceEnabled {
                    PhoneVoiceRecorderControl(photoID: targetID, onWillStartRecording: { videoController.pause() }) { promptButton }
                } else {
                    promptButton
                }

                if case .failed(let reason) = aiStatusMark {
                    WritingAIFailureRow(
                        reason: reason,
                        onRetry: retryAI,
                        onOpenSettings: { router.showSettings() }
                    )
                }
            } else if voiceEnabled {
                let ownCount = actions.ownVoiceCount(for: targetID)
                PhoneVoiceRecorderControl(photoID: targetID, onWillStartRecording: { videoController.pause() }) {
                    HStack(spacing: 6) {
                        Text("Voice memories", tableName: "Voice").font(.caption).foregroundStyle(Paper.muted)
                        if ownCount > 0 {
                            Text(String(localized: "\(ownCount) / \(VoiceMemoryRules.maxPerPhotoPerAuthor) clips", table: "Voice"))
                                .font(.caption2.monospacedDigit()).foregroundStyle(Paper.muted)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func memoryRow(
        _ item: WritingMemoryItem,
        coarsePlaceName: String?,
        translationGlossary: TranslationGlossary,
        firstMissingPackItemID: String?,
        onDownloadLanguagePack: @escaping @MainActor (TranslationLanguage, TranslationLanguage) async throws -> Void,
        arrival: CommentsNotificationArrival?,
        history: WritingMemoryVersionHistory?,
        aiStatusMark: WritingAIStatusMarkState,
        aiLastOrganizedAt: Date?,
        isWaitingForPartner: Bool = false
    ) -> some View {
        let effectiveArrival: CommentsNotificationArrival? = item.isMasked ? nil : arrival
        let effectiveHistory: WritingMemoryVersionHistory? = item.isMasked ? nil : history
        let resolvedPartnerName: String = AuthorNames.label(isOwn: false, myName: myName, partnerName: partnerName)
        let identifier: String = item.isOpened
            ? "writing.memory.opened"
            : (item.isOwn ? "writing.memory.own" : "writing.memory.partner")
        let authorRow = ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 6) {
                authorNameAndDot(item: item, arrival: effectiveArrival)
                earlierVersionsButton(item: item, history: effectiveHistory)
                Spacer(minLength: 4)
                if item.isOwn {
                    WritingAIStatusMark(
                        state: aiStatusMark,
                        lastOrganizedAt: aiLastOrganizedAt
                    )
                    if PhoneCoupleRitualPolicy.isEnabled, !item.memoryID.isEmpty { PhoneOwnMemoryPartnerStampBadge(memoryID: item.memoryID, partnerName: resolvedPartnerName) }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    authorNameAndDot(item: item, arrival: effectiveArrival)
                    Spacer(minLength: 4)
                    if item.isOwn {
                        WritingAIStatusMark(
                            state: aiStatusMark,
                            lastOrganizedAt: aiLastOrganizedAt
                        )
                        if PhoneCoupleRitualPolicy.isEnabled, !item.memoryID.isEmpty { PhoneOwnMemoryPartnerStampBadge(memoryID: item.memoryID, partnerName: resolvedPartnerName) }
                    }
                }
                earlierVersionsButton(item: item, history: effectiveHistory)
            }
        }

        let content = VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                authorRow

                if item.isOwn {
                    Button {
                        startEditing()
                    } label: {
                        Text(item.text)
                            .font(PaperType.memory)
                            .foregroundStyle(Paper.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAction(named: Text("Edit")) {
                        startEditing()
                    }
                    .accessibilityIdentifier(identifier)

                    if isWaitingForPartner { PhoneWaitingForPartnerLabel(itemID: ownWritingTargetID).padding(.top, 2) }

                    if case .failed(let reason) = aiStatusMark {
                        WritingAIFailureRow(
                            reason: reason,
                            onRetry: retryAI,
                            onOpenSettings: { router.showSettings() }
                        )
                        .padding(.top, 2)
                    }
                } else if item.isMasked {
                    PhoneBlindBoxVeilCard(partnerName: resolvedPartnerName, placeholderText: item.text, accessibilityID: "writing.memory.masked")
                } else {
                    let translationItemID: String = PhoneWritingTranslationSupport.memoryItemID(for: item)
                    TranslatedTextBlock(
                        itemID: translationItemID,
                        text: item.text,
                        author: .partner,
                        glossary: translationGlossary,
                        presentation: .expanded,
                        font: PaperType.memory,
                        foregroundStyle: Paper.ink,
                        translationContext: {
                            PhoneWritingTranslationSupport.memoryContext(
                                memoryID: translationItemID,
                                comments: item.memoryID.isEmpty ? [] : actions.comments(for: item.memoryID),
                                coarsePlaceName: coarsePlaceName
                            )
                        },
                        onDownloadLanguagePack: onDownloadLanguagePack,
                        onOpenAISettings: { router.showSettings() },
                        accessibilityIDPrefix: identifier,
                        showsLanguagePackPrompt: PhoneWritingTranslationSupport.showsLanguagePackPrompt(
                            for: translationItemID,
                            firstMissingItemID: firstMissingPackItemID
                        ),
                        aiNotConfiguredMessage: PhoneTranslationGuidance.aiNotConfiguredMessage,
                        aiNotConfiguredActionTitle: PhoneTranslationGuidance.aiNotConfiguredActionTitle
                    )
                    if PhoneCoupleRitualPolicy.isEnabled, !item.memoryID.isEmpty { PhonePartnerMemoryStampsView(memoryID: item.memoryID) }
                }

                if item.isUnsent {
                    HStack(spacing: 4) {
                        Image(systemName: "icloud.slash")
                            .accessibilityHidden(true)
                        Text("Not synced yet")
                    }
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .padding(.top, 2)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("writing.unsent")
                }
            }

            if !item.memoryID.isEmpty && !item.isMasked {
                MemoryCommentsBlock(
                    memoryID: item.memoryID,
                    highlight: effectiveArrival?.highlight ?? .none,
                    alwaysShowsComposer: effectiveArrival != nil,
                    defaultComposerTarget: effectiveArrival?.composerTarget,
                    showsAuthorAvatar: true,
                    coarsePlaceName: coarsePlaceName,
                    glossary: translationGlossary,
                    showsLanguagePackPrompt: { (commentID: String) in
                        PhoneWritingTranslationSupport.showsLanguagePackPrompt(
                            for: commentID,
                            firstMissingItemID: firstMissingPackItemID
                        )
                    },
                    onDownloadLanguagePack: onDownloadLanguagePack,
                    aiNotConfiguredMessage: PhoneTranslationGuidance.aiNotConfiguredMessage,
                    aiNotConfiguredActionTitle: PhoneTranslationGuidance.aiNotConfiguredActionTitle,
                    onOpenAISettings: { router.showSettings() },
                    activeTarget: $activeCommentTarget,
                    focusedTarget: $focusedCommentTarget
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        if effectiveArrival != nil {
            content
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("comments.notificationCard")
        } else {
            content
        }
    }

    private func authorNameAndDot(
        item: WritingMemoryItem,
        arrival: CommentsNotificationArrival?
    ) -> some View {
        let authorLabel: String = AuthorNames.label(isOwn: item.isOwn, myName: myName, partnerName: partnerName)
        return HStack(alignment: .center, spacing: 6) {
            PhoneAuthorInlineAvatar(
                face: PhoneAuthorInlineAvatar.faceImage(isOwn: item.isOwn, people: people),
                name: authorLabel,
                isOwn: item.isOwn
            )
            Text(authorLabel)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(item.isOwn ? Paper.accent : Paper.partner)
                .fixedSize(horizontal: false, vertical: true)
            if arrival?.highlight == .memory(item.memoryID) {
                CommentNewDot()
            }
        }
    }

    @ViewBuilder
    private func earlierVersionsButton(
        item: WritingMemoryItem,
        history: WritingMemoryVersionHistory?
    ) -> some View {
        if let history, history.hasEarlierVersions {
            CompactInlineHitArea(visualMinHeight: 24, alignment: .center) {
                Text("Earlier versions")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .fixedSize()
            } control: {
                Button("Earlier versions") {
                    presentingVersions = history
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, 6)
                .fixedSize()
                .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                .contentShape(Rectangle())
                .accessibilityIdentifier("writing.earlierVersions.\(item.isOwn ? "own" : "partner")")
            }
        }
    }

    /// Focuses the inline reply field once when opening a photo from a
    /// notification about a partner's new memory or reply (mock-up B6).
    private func focusNotificationArrivalIfNeeded(_ arrival: CommentsNotificationArrival?) async {
        guard mode == .reading, let arrival else { return }
        let key: String = CommentsArrivalResolver.taskKey(photoID: activePhotoID, arrival: arrival)
        guard focusedNotificationKey != key else { return }
        focusedNotificationKey = key
        activeCommentTarget = arrival.composerTarget
        guard arrival.highlight != .none else { return }
        await TransitionFreezeGate.shared.waitUntilSettled()
        guard !Task.isCancelled, mode == .reading else { return }
        focusedCommentTarget = arrival.composerTarget
    }

    // MARK: Actions & lifecycle

    private func orderedMemories(
        for photo: TimelineItemSnapshot?,
        localDeckPhoto: RecentLocalPhoto?
    ) -> [WritingMemoryItem] {
        if let photo {
            let writingTargetID: String = ownWritingTargetID
            return PhoneWritingBlindBoxSupport.orderedMemories(
                for: photo,
                ownMemoryText: actions.memoryText(for: writingTargetID),
                savedOwnMemoryText: actions.savedOwnMemoryText(for: writingTargetID),
                unsentMemoryIDs: status.unsentMemoryIDs,
                openedMemoryID: activeMemoryID
            )
        }
        if let localDeckPhoto {
            let trimmed: String = localDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            return [
                WritingMemoryItem(
                    id: "local-own-\(localDeckPhoto.id)",
                    memoryID: "",
                    text: trimmed,
                    isOwn: true,
                    isUnsent: false,
                    isOpened: false
                ),
            ]
        }
        return []
    }

    static func mergedSupplementary(
        primaryID: String,
        counterpartIDs: [String],
        lookup: (String) -> WritingSupplementaryData
    ) -> WritingSupplementaryData {
        let base = lookup(primaryID)
        guard !counterpartIDs.isEmpty else { return base }
        var versions = base.versionsByMemoryID
        for counterpartID in counterpartIDs {
            let extra = lookup(counterpartID)
            for (memoryID, history) in extra.versionsByMemoryID where versions[memoryID] == nil {
                versions[memoryID] = history
            }
        }
        return WritingSupplementaryData(
            correctedFrom: base.correctedFrom,
            placeDescription: base.placeDescription,
            versionsByMemoryID: versions
        )
    }

    private func configureIfNeeded(photo: TimelineItemSnapshot?, deckPhoto: RecentLocalPhoto?) {
        let currentID: String = activePhotoID
        guard configuredPhotoID != currentID else { return }
        if let photo {
            let writingTargetID: String = ownWritingTargetID
            configuredPhotoID = currentID
            localAutosaveTask?.cancel()
            localAutosaveTask = nil
            localUnsentWords = nil
            unsentWordsRecipients = nil
            lastFinishedCount = actions.memoryFinishedCount[writingTargetID] ?? 0
            acknowledgedOrganizedCount = 0
            let hasActiveDraft: Bool = actions.isWriting(photoID: writingTargetID) || actions.memoryDrafts[writingTargetID] != nil
            let hasOwnMemory: Bool = !actions.memoryText(for: writingTargetID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || photo.memories.contains { (snippet: TimelineMemorySnippet) in
                    snippet.isOwn && !snippet.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
            let explicitWriteEntry: Bool = activeOpensForWriting
            if opensForWriting {
                hasConsumedInitialWriteEntry = true
            }
            let initial: WritingPageMode = WritingPageLayout.initialMode(
                openedMemoryID: activeMemoryID,
                hasActiveDraft: hasActiveDraft,
                hasOwnMemory: hasOwnMemory,
                opensForWriting: explicitWriteEntry,
                hasUnsentWords: explicitWriteEntry && daily?.quickSend?.unsentWords(forPhotoIDs: samePhotoIDs).isEmpty == false
            )
            mode = initial
            if initial == .typing {
                boxSittings.begin(on: writingTargetID)
                actions.beginWriting(for: writingTargetID)
                giveBackUnsentWords()
                hasSavedDraftInSitting = hasActiveDraft && (actions.draftSavedCount[writingTargetID] ?? 0) > 0
                draftHasUnsavedEdits = false
                let shouldAutoFocus: Bool = WritingPageLayout.shouldAutoFocusOnOpen(
                    initialMode: initial,
                    opensForWriting: explicitWriteEntry
                )
                pendingFocusOnTypingAppear = shouldAutoFocus
                isEditorFocused = shouldAutoFocus
                if shouldAutoFocus {
                    isChromeHidden = false
                    Task { @MainActor in
                        await Task.yield()
                        if mode == .typing, pendingFocusOnTypingAppear {
                            pendingFocusOnTypingAppear = false
                            isEditorFocused = true
                        }
                    }
                }
            }
            return
        }
        guard let deckPhoto, let localDeck else { return }
        configuredPhotoID = currentID
        localAutosaveTask?.cancel()
        localAutosaveTask = nil
        let initial: String = localDeck.initialDraft(for: deckPhoto, actions: actions)
        localDraftText = initial
        localDraftBaseline = initial
        localUnsentWords = nil
        Task { await showWordsFoundLater() }
        unsentWordsRecipients = nil
        hasSavedDraftInSitting = false
        draftHasUnsavedEdits = false
        let explicitWriteEntry: Bool = activeOpensForWriting
        if opensForWriting {
            hasConsumedInitialWriteEntry = true
        }
        mode = explicitWriteEntry ? .typing : .reading
        if explicitWriteEntry {
            giveBackUnsentWords()
            pendingFocusOnTypingAppear = true
            isEditorFocused = true
            isChromeHidden = false
            Task { @MainActor in
                await Task.yield()
                if mode == .typing, pendingFocusOnTypingAppear {
                    pendingFocusOnTypingAppear = false
                    isEditorFocused = true
                }
            }
        }
    }

    private func switchToPhoto(_ nextPhotoID: String, consumeInitialWriteEntry: Bool = true) {
        let previousID: String = activePhotoID
        let nextCanonicalID: String = localDeck != nil ? nextPhotoID : shelf.primaryPhotoID(for: nextPhotoID)
        guard nextCanonicalID != previousID else { return }
        videoController.stop()
        livePhotoLoader.stop()
        actions.finishVoiceRecordingIfActive()
        actions.stopVoicePlayback()
        if isLocalOnlyPhoto, let previousDeckPhoto = activeDeckPhoto {
            flushLocalDraftIfDirty(for: previousDeckPhoto, stage: .finished, markSavedIndicator: false)
            localSittingPhotoID = nil
        } else {
            let previousWritingTargetID: String = ownWritingTargetID
            actions.leaveWriting(for: previousWritingTargetID)
        }
        finishOtherSittings()
        boxSittings.begin(on: nil)
        isBoxSetAside = false
        localWordsBeforeBox = nil
        photoBrightness = nil
        pendingFocusOnTypingAppear = false
        if consumeInitialWriteEntry, opensForWriting {
            hasConsumedInitialWriteEntry = true
        }
        isEditorFocused = false
        isShowingPlaceDescription = false
        isShowingExpandedEditor = false
        focusedCommentTarget = nil
        activeCommentTarget = nil
        isPhotoZoomed = false
        quickSendErrorMessage = nil
        zoomResetToken += 1
        dragTranslationY = 0
        isDraggingVertically = false
        currentPhotoID = nextCanonicalID
        zoomSession?.activePhotoID = nextCanonicalID
        zoomSession?.isZoomed = false
        zoomSession?.isEditorFocused = false
        configuredPhotoID = nil
        libraryShownPhotoID = nil
        configureIfNeeded(photo: activeLibraryPhoto, deckPhoto: activeDeckPhoto)
        showRecentWordsIfPhotoLeft()
        syncZoomSessionState()
    }

    private func syncZoomSessionState() {
        guard let zoomSession else { return }
        zoomSession.activePhotoID = activePhotoID
        zoomSession.isZoomed = isPhotoZoomed
        zoomSession.isEditorFocused = isEditorFocused || focusedCommentTarget != nil
        let immersiveNow: Bool = isImmersiveFullscreen
        let immersiveChanged: Bool = zoomSession.isImmersiveFullscreen != immersiveNow
        zoomSession.isImmersiveFullscreen = immersiveNow
        if immersiveChanged {
            zoomSession.onImmersiveChanged?(immersiveNow)
        }
        zoomSession.hasPresentedSheet = presentingVersions != nil || isShowingExpandedEditor || isShowingQuickSendModal
        zoomSession.hasMultiplePages = pagingPhotoIDs.count > 1
        zoomSession.aspectRatioProvider = { [shelf, thumbnails, loadedAspectRatioByPhotoID] id in
            if thumbnails.isSyntheticDemo(photoID: id) {
                return thumbnails.displayAspectRatio(for: id, shelfAspectRatio: shelf.aspectRatio(for: id))
            }
            if let loaded = loadedAspectRatioByPhotoID[id], loaded.isFinite, loaded > 0 {
                return loaded
            }
            return thumbnails.displayAspectRatio(for: id, shelfAspectRatio: shelf.aspectRatio(for: id))
        }
        let targetID: String = ownWritingTargetID
        zoomSession.onBeforeDismiss = { [videoController, livePhotoLoader, actions] in
            videoController.stop()
            livePhotoLoader.stop()
            actions.leaveWriting(for: targetID)
        }
    }

    private func startEditing() {
        isScrubbingFilmstrip = false
        videoController.pause()
        focusedCommentTarget = nil
        isChromeHidden = false
        isPhotoZoomed = false
        quickSendErrorMessage = nil
        zoomResetToken += 1
        if boxLostItsPhoto || isBoxSetAside {
            boxSittings.startAnew()
        } else {
            finishOtherSittings()
            boxSittings.begin(on: isLocalOnlyPhoto ? nil : ownWritingTargetID)
        }
        isBoxSetAside = false
        if !isLocalOnlyPhoto {
            actions.beginWriting(for: ownWritingTargetID)
        }
        giveBackUnsentWords()
        hasSavedDraftInSitting = false
        draftHasUnsavedEdits = false
        isShowingPlaceDescription = false
        pendingFocusOnTypingAppear = true
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            mode = .typing
        }
        isEditorFocused = true
        Task { @MainActor in
            await Task.yield()
            if mode == .typing, pendingFocusOnTypingAppear {
                pendingFocusOnTypingAppear = false
                isEditorFocused = true
            }
        }
    }

    /// A Recent photo in no chapter may still have a memory in the library.
    /// Its words fill the box when they are found, unless someone typed first.
    private func showWordsFoundLater() async {
        guard let localDeck, let deckPhoto = activeDeckPhoto,
              await localDeck.findCloudIdentifier(for: deckPhoto),
              activePhotoID == deckPhoto.id, isLocalOnlyPhoto,
              localSittingPhotoID == nil, localUnsentWords == nil,
              !draftHasUnsavedEdits, localDraftText == localDraftBaseline else { return }
        let words: String = localDeck.initialDraft(for: deckPhoto, actions: actions)
        localDraftText = words
        localDraftBaseline = words
    }

    private func scheduleLocalAutosave(for deckPhoto: RecentLocalPhoto) {
        localAutosaveTask?.cancel()
        let photoID: String = deckPhoto.id
        localAutosaveTask = Task { @MainActor in
            try? await Task.sleep(for: PhoneActions.defaultAutosaveDelay)
            guard !Task.isCancelled, activePhotoID == photoID, let currentDeckPhoto = activeDeckPhoto else { return }
            flushLocalDraftIfDirty(for: currentDeckPhoto, stage: .pause, markSavedIndicator: true)
        }
    }

    @discardableResult
    private func flushLocalDraftIfDirty(
        for deckPhoto: RecentLocalPhoto,
        stage: RecentDraftStage,
        markSavedIndicator: Bool
    ) -> Bool {
        localAutosaveTask?.cancel()
        localAutosaveTask = nil
        defer {
            if stage == .finished {
                localWordsBeforeBox = nil
                actions.leaveRecentWriting(localIdentifier: deckPhoto.localAssetID ?? deckPhoto.id)
            }
        }
        let trimmed: String = localDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let baselineTrimmed: String = localDraftBaseline.trimmingCharacters(in: .whitespacesAndNewlines)
        let mustFinish: Bool = stage != .pause && localDeck?.hasUnfinishedDraft(for: deckPhoto) == true
        guard draftHasUnsavedEdits || trimmed != baselineTrimmed || mustFinish else { return false }
        localDeck?.saveDraft(
            localDraftText,
            for: deckPhoto,
            stage: stage,
            openedWith: localUnsentWords?.previous ?? localDraftBaseline,
            actions: actions
        )
        if let localUnsentWords {
            daily?.quickSend?.discardUnsentWords(draftIDs: localUnsentWords.draftIDs)
            localDraftBaseline = localUnsentWords.previous
            self.localUnsentWords = nil
        }
        if markSavedIndicator {
            withAnimation(Motion.fadeIn) {
                draftHasUnsavedEdits = false
                hasSavedDraftInSitting = true
            }
        } else {
            draftHasUnsavedEdits = false
        }
        return true
    }

    private func togglePlaceDescription() {
        withAnimation(reduceMotion ? Motion.fadeIn : Motion.move) {
            isShowingPlaceDescription.toggle()
        }
    }

    private func undoAI(_ noteID: String) {
        // Motion spec 6.5: Undo swaps back directly without animation.
        skipNextPlaceAnimation = true
        isShowingPlaceDescription = false
        actions.undoAI(noteID: noteID)
        supplementaryByPhotoID.removeValue(forKey: Self.supplementaryCacheKey(
            activeLibraryPhotoID: activeLibraryPhotoID,
            activePhotoID: activePhotoID
        ))
        Task { @MainActor in
            await Task.yield()
            skipNextPlaceAnimation = false
        }
    }

    static func supplementaryCacheKey(activeLibraryPhotoID: String?, activePhotoID: String) -> String {
        activeLibraryPhotoID ?? activePhotoID
    }

    private var boxLostItsPhoto: Bool {
        boxSittings.lostItsPhoto(
            isLocalOnly: isLocalOnlyPhoto,
            isTypedUnderRecent: localSittingPhotoID != nil,
            isOpen: { actions.isWriting(photoID: $0) || actions.isSetAside(photoID: $0) }
        )
    }

    /// A Recent photo's library copy left while the page is open: the Recent
    /// field starts with this photo's own words, not those of a photo shown
    /// earlier. Words of the open box stay with the box.
    private func showRecentWordsIfPhotoLeft() {
        guard isLocalOnlyPhoto, let localDeck, let deckPhoto = activeDeckPhoto else {
            if activeLibraryPhoto != nil { libraryShownPhotoID = activePhotoID }
            return
        }
        guard libraryShownPhotoID == activePhotoID, localSittingPhotoID == nil else { return }
        libraryShownPhotoID = nil
        localWordsBeforeBox = nil
        localAutosaveTask?.cancel()
        localAutosaveTask = nil
        let words: String = localDeck.initialDraft(for: deckPhoto, actions: actions)
        let isOpenBox: Bool = boxSittings.photoIDs.contains { actions.memoryText(for: $0) == words }
        localDraftText = isOpenBox ? "" : words
        localDraftBaseline = localDraftText
        localUnsentWords = nil
        draftHasUnsavedEdits = false
    }

    /// The box was left: words typed in it before the page turned to another
    /// photo are finished too.
    private func finishOtherSittings() {
        let current: String? = isLocalOnlyPhoto ? nil : ownWritingTargetID
        for photoID in boxSittings.photoIDs where photoID != current { actions.leaveWriting(for: photoID) }
        boxSittings.begin(on: current.flatMap { actions.isWriting(photoID: $0) ? $0 : nil })
    }

    /// `fieldClosed`: only the field went away, which a photo that leaves can
    /// cause too. The box then stays open until the person finishes or leaves.
    private func commitWritingIfNeeded(settleToReading: Bool, fieldClosed: Bool = false) {
        let staysOpen: Bool = fieldClosed && boxLostItsPhoto
        isBoxSetAside = false
        defer { if !staysOpen { finishOtherSittings() } }
        pendingFocusOnTypingAppear = false
        if isLocalOnlyPhoto, let deckPhoto = activeDeckPhoto {
            if let words = untouchedLocalUnsentWords {
                localDraftText = words.previous
                localDraftBaseline = words.previous
                localUnsentWords = nil
            }
            let trimmed: String = localDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
            let baselineTrimmed: String = localDraftBaseline.trimmingCharacters(in: .whitespacesAndNewlines)
            let didCommitChangedText: Bool = trimmed != baselineTrimmed
            _ = flushLocalDraftIfDirty(for: deckPhoto, stage: .finished, markSavedIndicator: false)
            localDraftBaseline = localDraftText
            localSittingPhotoID = nil
            if !didCommitChangedText {
                hasSavedDraftInSitting = false
            }
            guard settleToReading else { return }
            if mode != .reading {
                if didCommitChangedText {
                    withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                        mode = .reading
                    }
                } else {
                    mode = .reading
                }
            }
            if didCommitChangedText && !trimmed.isEmpty {
                sentPlaneTrigger += 1
            }
            return
        }
        let writingTargetID: String = ownWritingTargetID
        let currentID: String = activeLibraryPhotoID ?? activePhotoID
        let saved: Bool = actions.leaveWriting(for: writingTargetID)
        guard saved else { return }
        draftHasUnsavedEdits = false

        let finishedNow: Int = actions.memoryFinishedCount[writingTargetID] ?? 0
        let hasOwnNow: Bool = !actions.memoryText(for: writingTargetID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        let feedback: WritingSentFeedbackPolicy.Transition = WritingSentFeedbackPolicy.resolve(
            lastFinishedCount: lastFinishedCount,
            finishedNow: finishedNow,
            settleToReading: settleToReading,
            hasOwnMemory: hasOwnNow
        )
        let didCommitChangedText: Bool = feedback.didCommitChangedText
        lastFinishedCount = feedback.nextLastFinishedCount
        if !didCommitChangedText {
            // Leaving without changing text closes quietly: suppress any
            // previously completed AI checkmark and any draft-saved label.
            hasSavedDraftInSitting = false
            acknowledgedOrganizedCount = max(
                acknowledgedOrganizedCount,
                max(
                    actions.aiOrganizedCount(for: writingTargetID),
                    actions.aiOrganizedCount(for: currentID)
                )
            )
        }

        guard settleToReading else { return }
        if mode != .reading {
            if didCommitChangedText {
                withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                    mode = .reading
                }
            } else {
                // Quiet close: no bounce animation when text did not change.
                mode = .reading
            }
        }
        if feedback.shouldPlayPaperPlaneAndHaptic {
            sentPlaneTrigger += 1
        }
    }

    /// Saves the open box and settles the page. The person has not left the
    /// box: until they do, a daily-only send takes it all back, and the AI
    /// reads none of it.
    private func commitForBackground() {
        for photoID in boxSittings.photoIDs where isLocalOnlyPhoto || photoID != ownWritingTargetID {
            actions.commitForBackground(for: photoID)
        }
        if isLocalOnlyPhoto, let deckPhoto = activeDeckPhoto {
            guard untouchedLocalUnsentWords == nil else { return }
            // An empty box stays open, as in `PhoneActions.commitForBackground`.
            guard !localDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                _ = flushLocalDraftIfDirty(for: deckPhoto, stage: .pause, markSavedIndicator: false)
                return
            }
            let wordsBefore: String = localWordsBeforeBox ?? localUnsentWords?.previous ?? localDraftBaseline
            if flushLocalDraftIfDirty(for: deckPhoto, stage: .background, markSavedIndicator: false) {
                localWordsBeforeBox = wordsBefore
            }
            localDraftBaseline = localDraftText
            localSittingPhotoID = nil
            if mode == .typing {
                isBoxSetAside = true
                isEditorFocused = false
                mode = .reading
            }
            return
        }
        let writingTargetID: String = ownWritingTargetID
        // Untouched words given back stay in the open box, as above.
        if !actions.unsentDraftIDs(for: writingTargetID).isEmpty, !actions.hasUncommittedEdits(for: writingTargetID) { return }
        let currentID: String = activeLibraryPhotoID ?? activePhotoID
        let saved: Bool = actions.commitForBackground(for: writingTargetID)
        guard saved else { return }
        draftHasUnsavedEdits = false
        let finishedNow: Int = actions.memoryFinishedCount[writingTargetID] ?? 0
        let didCommitChangedText: Bool = finishedNow > lastFinishedCount
        if didCommitChangedText {
            lastFinishedCount = finishedNow
        } else {
            hasSavedDraftInSitting = false
        }
        // The AI reads nothing now, so no checkmark of an earlier time shows.
        acknowledgedOrganizedCount = max(
            acknowledgedOrganizedCount,
            max(
                actions.aiOrganizedCount(for: writingTargetID),
                actions.aiOrganizedCount(for: currentID)
            )
        )
        let hasOwnNow: Bool = !actions.memoryText(for: writingTargetID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        if mode == .typing && hasOwnNow {
            isBoxSetAside = true
            isEditorFocused = false
            mode = .reading
        }
    }

    private func retryAI() {
        let targetID: String = ownWritingTargetID
        if mode == .typing, draftHasUnsavedEdits || actions.hasUncommittedEdits(for: targetID) {
            isEditorFocused = false
            commitWritingIfNeeded(settleToReading: true)
            return
        }
        _ = actions.retryOrganizing(for: targetID)
    }

    private func toggleFavorite() {
        guard let currentID: String = activeLibraryPhotoID else { return }
        let foldedIDs: [String] = shelf.foldedPhotoIDs(for: currentID)
        let favoritedIDs: [String] = foldedIDs.filter { actions.isFavorite(photoID: $0) }
        var didToggle = false
        if !favoritedIDs.isEmpty {
            for id in favoritedIDs {
                if actions.toggleFavorite(for: id) != nil { didToggle = true }
            }
        } else {
            didToggle = actions.toggleFavorite(for: currentID) != nil
        }
        guard didToggle else { return }
        guard !reduceMotion else { return }
        withAnimation(Motion.pop) {
            favoritePulse = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            withAnimation(Motion.quick) {
                favoritePulse = false
            }
        }
    }

    // MARK: Fullscreen toggle & vertical pull-down dismiss (A-12, motion.md 6.1)

    /// Pure opacity/tone fade for toggling viewer chrome: stays animated under
    /// Reduce Motion (no displacement or scale), matching Apple Photos.
    static func chromeToggleAnimation(hiding: Bool) -> Animation {
        hiding ? Motion.fadeOut : Motion.fadeIn
    }

    private func handleBackdropSingleTap() {
        if isEditorFocused {
            isEditorFocused = false
            return
        }
        if isEditingVoiceTranscript {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            return
        }
        let hasPendingLocalEdits: Bool = draftHasUnsavedEdits
            || localDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
                != localDraftBaseline.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode == .typing && (isLocalOnlyPhoto ? hasPendingLocalEdits : actions.hasUncommittedEdits(for: ownWritingTargetID)) {
            commitWritingIfNeeded(settleToReading: true)
            return
        }
        let willHide: Bool = !isChromeHidden
        withAnimation(Self.chromeToggleAnimation(hiding: willHide)) {
            isChromeHidden = willHide
        }
        if !willHide && isPhotoZoomed {
            zoomResetToken += 1
        }
    }

    /// The pull-down that closes a fitted photo on Reduce Motion and
    /// `NavigationStack` routes. Shares `PhotoZoomDismissPolicy`'s single-finger,
    /// non-pinching, non-zoomed, non-sheet guards (plus keyboard-focus blocking
    /// on the Moments modal route where `zoomSession != nil`) while yielding
    /// sideways drags to the pager and leading-edge swipes to back navigation.
    private func verticalDismissGesture(containerSize: CGSize) -> PhotoDismissPanGesture {
        PhotoDismissPanGesture(
            canBegin: { (start: CGPoint, translation: CGSize, velocity: CGSize, touchCount: Int, hasActiveTextInput: Bool) -> Bool in
                PhotoZoomDismissPolicy.shouldBeginFallbackPan(
                    touchCount: touchCount,
                    hasMultipleTouches: hasMultipleActiveTouches,
                    isZoomed: isPhotoCurrentlyZoomed,
                    isPinching: isPhotoCurrentlyPinching,
                    isEditorFocused: isAnyWritingInputFocused || hasActiveTextInput,
                    blocksWhenEditorFocused: blocksKeyboardDismiss,
                    hasPresentedSheet: hasPresentedModalSheet,
                    startX: Double(start.x),
                    viewportWidth: Double(containerSize.width),
                    translationX: Double(translation.width),
                    translationY: Double(translation.height),
                    velocityX: Double(velocity.width),
                    velocityY: Double(velocity.height),
                    isRightToLeft: layoutDirection == .rightToLeft,
                    leadingEdgeBand: Double(PhoneInteractivePopPolicy.leadingEdgeBand)
                )
            },
            shouldCancel: {
                isFallbackDismissBlocked
            },
            onChanged: { (translation: CGSize) in
                guard !isFallbackDismissBlocked else {
                    return
                }
                if !isDraggingVertically {
                    isDraggingVertically = true
                }
                let down = CGFloat(PhotoDismissDrag.clampedTranslationY(Double(translation.height)))
                dragTranslationY = down
                crossedCloseThreshold = PhotoDismissDrag.crossedThreshold(for: Double(down))
            },
            onEnded: { (translation: CGSize, velocity: CGSize, cancelled: Bool) in
                let wasDragging: Bool = isDraggingVertically
                isDraggingVertically = false
                crossedCloseThreshold = false
                guard !isFallbackDismissBlocked, wasDragging || dragTranslationY != 0 else {
                    if dragTranslationY != 0 {
                        withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                            dragTranslationY = 0
                        }
                    }
                    return
                }

                let down = Double(PhotoDismissDrag.clampedTranslationY(Double(translation.height)))
                if !cancelled, wasDragging,
                   PhotoDismissDrag.shouldDismiss(translationY: down, velocityY: Double(velocity.height)) {
                    isDismissing = true
                    videoController.stop()
                    livePhotoLoader.stop()
                    commitWritingIfNeeded(settleToReading: false)
                    dismiss()
                } else {
                    withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                        dragTranslationY = 0
                    }
                }
            }
        )
    }

    private func playEntrance() async {
        if reduceMotion {
            withAnimation(Motion.fadeIn) {
                backShown = true
                trailingShown = true
                panelShown = true
            }
            return
        }
        // Motion spec 6.1: back button 0.12 s, trailing 0.17 s (glass),
        // panel 0.14 s (rises 48 pt, move).
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        withAnimation(Animation.tempo(.glass)) {
            backShown = true
        }
        try? await Task.sleep(for: .milliseconds(20))
        guard !Task.isCancelled else { return }
        withAnimation(Motion.move) {
            panelShown = true
        }
        try? await Task.sleep(for: .milliseconds(30))
        guard !Task.isCancelled else { return }
        withAnimation(Animation.tempo(.glass)) {
            trailingShown = true
        }
    }

    private func resolvedAspectRatio(for photoID: String) -> Double? {
        if let loaded = loadedAspectRatioByPhotoID[photoID], loaded.isFinite, loaded > 0 {
            return loaded
        }
        let libraryID: String = localDeck?.libraryPhotoID(for: photoID, in: shelf) ?? photoID
        if let shelfRatio = shelf.aspectRatio(for: libraryID), shelfRatio.isFinite, shelfRatio > 0 {
            return shelfRatio
        }
        let cached: UIImage?
        if let localDeck {
            cached = localDeck.bestCachedImage(for: photoID, thumbnails: thumbnails, shelf: shelf)
        } else {
            cached = thumbnails.bestCachedImage(for: libraryID)
        }
        if let cached,
           cached.size.width > 0, cached.size.height > 0 {
            let ratio = Double(cached.size.width / cached.size.height)
            if ratio.isFinite, ratio > 0 {
                return ratio
            }
        }
        return nil
    }

    private func refreshWindowMetrics() {
        let metrics = Self.currentWindowMetrics()
        if abs(metrics.size.width - fixedWindowSize.width) > 0.5 || abs(metrics.size.height - fixedWindowSize.height) > 0.5 {
            fixedWindowSize = metrics.size
        }
        if abs(metrics.safeTop - fixedSafeTop) > 0.5 {
            fixedSafeTop = metrics.safeTop
        }
        if abs(metrics.safeBottom - fixedSafeBottom) > 0.5 {
            fixedSafeBottom = metrics.safeBottom
        }
    }

    @MainActor
    private static func currentWindowMetrics() -> (size: CGSize, safeTop: CGFloat, safeBottom: CGFloat) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow: UIWindow? = activeScene?.keyWindow ?? activeScene?.windows.first
        let size: CGSize
        if let windowSize = keyWindow?.bounds.size, windowSize.width > 0, windowSize.height > 0 {
            size = windowSize
        } else if let screenSize = activeScene?.screen.bounds.size, screenSize.width > 0, screenSize.height > 0 {
            size = screenSize
        } else {
            size = CGSize(width: 393, height: 852)
        }
        let safeTop: CGFloat = keyWindow?.safeAreaInsets.top ?? 59
        let safeBottom: CGFloat = keyWindow?.safeAreaInsets.bottom ?? 34
        return (size: size, safeTop: safeTop, safeBottom: safeBottom)
    }

    // MARK: S5a Quick Send (behind DailyCirclesFlag)

    private var isDailyQuickSendActive: Bool { daily?.isDailyCirclesEnabled == true }
    private var isShowingQuickSendModal: Bool { isShowingRecipientPicker || circleSheet != nil || externalShareItems != nil }
    private var hasPartnerShareForQuickSend: Bool { status.facts.sharing == .joined || status.facts.sharing == .invited }

    /// Who will read the words saved on this photo without sending them.
    private var wordsAudience: WordsAudience {
        let targetID: String = ownWritingTargetID
        // The shelf leaves out a photo whose chapter this phone does not have,
        // so the chapter is then read from the photo itself.
        let chapterID: String? = activeLibraryPhoto?.tripID ?? shelf.chapterID(containingPhoto: targetID)
            ?? actions.storedChapterID(ofPhoto: localDeck?.storedLibraryPhotoID(for: activePhotoID) ?? targetID)
        return WordsAudience.resolve(
            account: status.facts.account,
            sharing: status.facts.sharing,
            isShareStateSettled: status.isShareStateSettled,
            sharedChapterIDs: shelf.sharedChapterIDs,
            zoneChapterIDs: status.zoneTripIDs,
            chapterID: chapterID,
            isOnOtherPersonsPhoto: targetID != shelf.primaryPhotoID(for: targetID)
                || actions.mediaPlaybackInfo(for: targetID)?.isOwnPhoto == false,
            isPhotoUnplaced: activeLibraryPhoto == nil,
            isChapterMissing: chapterID.map { id in !shelf.cards.contains { $0.id == id } } ?? false
        )
    }

    /// The line under the open photo's place, or nil when there is nothing
    /// certain to say.
    private func audienceLine(for photo: TimelineItemSnapshot, isWaitingForPartner: Bool) -> PhotoAudienceLine? {
        let targetID: String = ownWritingTargetID
        let isWriting: Bool = mode == .typing
        let sharing: SyncStatusFacts.Sharing = status.facts.sharing
        let words: WordsAudience = wordsAudience
        let chapterID: String? = photo.tripID ?? shelf.chapterID(containingPhoto: photo.id)
        let isChapterShared: Bool = status.isShareStateSettled
            && chapterID.map { shelf.sharedChapterIDs?.contains($0) ?? true } == true
        // With the partner's copy of the same photo, which is folded into it.
        let copies = Set([photo.id, targetID] + shelf.foldedPhotoIDs(for: photo.id))
        let inZone: Bool? = status.sharedZoneHolds(photoIDs: copies, isChapterShared: isChapterShared)
        let audience: PhotoAudience?
        if isWriting {
            audience = PhotoAudience.whileWriting(
                sharing: sharing, words: words, isPhotoInSharedZone: inZone,
                sendingTo: isDailyQuickSendActive ? resolvedQuickSendState.selectedRecipients : [],
                areOwnWordsSealed: actions.isOwnMemorySealed(for: targetID)
            )
        } else {
            audience = PhotoAudience.resolve(
                sharing: sharing, words: words, isPhotoInSharedZone: inZone,
                isChapterShared: isChapterShared, areOwnWordsSealed: isWaitingForPartner,
                mayBeInDaily: mayBeInDaily(photo.id, targetID)
            )
        }
        guard let audience else { return nil }
        return PhotoAudienceLine(
            audience: audience, isWriting: isWriting, myName: myName, partnerName: partnerName,
            chapterName: chapterID.flatMap { id in shelf.cards.first { $0.id == id }?.name },
            onOpenChapter: chapterID.map { id in { router.showChapter(id) } }
        )
    }

    /// Whether other people may have a copy of the photo in Daily; true also
    /// when this phone cannot trace every post this person sent.
    private func mayBeInDaily(_ photoIDs: String...) -> Bool {
        guard let sent = daily?.sentPhotoIDs else { return true }
        let shown = Set(photoIDs.map(shelf.primaryPhotoID(for:)))
        return sent.contains { photoIDs.contains($0) || shown.contains(shelf.primaryPhotoID(for: $0)) }
    }

    private var resolvedQuickSendState: DailyQuickSendState {
        if let quickSendState { return quickSendState }
        let myInit = myName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "M"
        let partnerInit = partnerName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "P"
        return daily?.quickSend?.makeQuickSendState(
            hasPartnerShare: hasPartnerShareForQuickSend,
            myInitial: myInit, partnerInitial: partnerInit
        ) ?? DailyQuickSendState(hasPartnerShare: hasPartnerShareForQuickSend)
    }

    private var quickSendStateBinding: Binding<DailyQuickSendState> {
        Binding(
            get: { resolvedQuickSendState },
            set: { updated in
                quickSendManualFlag.setManual(updated.hasManualSelection)
                quickSendState = updated
            }
        )
    }

    private var quickSendAvatars: [DailyRecipient: [Image]] {
        let coupleFaces = [people?.selfAvatarImage(), people?.partnerAvatarImage()].compactMap { $0 }
        return coupleFaces.isEmpty ? [:] : [.couple: coupleFaces]
    }

    private func refreshQuickSendAndMatchFaces() async {
        guard isDailyQuickSendActive, let quickSend = daily?.quickSend else { return }
        quickSend.refreshCircles()
        quickSendManualFlag.setManual(false)
        let myInit = myName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "M"
        let partnerInit = partnerName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "P"
        var initial = quickSend.makeQuickSendState(
            hasPartnerShare: hasPartnerShareForQuickSend, myInitial: myInit, partnerInitial: partnerInit
        )
        if let unsentWordsRecipients {
            initial.setManualRecipients(unsentWordsRecipients)
            quickSendManualFlag.setManual(true)
        }
        quickSendState = initial
        let knownIDs: Set<String> = activeLibraryPhotoID.map { people?.personIDs(forPhoto: $0) ?? [] } ?? []
        let photoIDForMatch = activePhotoID
        let cachedImage = currentDisplayUIImage(for: photoIDForMatch)?.cgImage
        let manualFlag = quickSendManualFlag
        let outcome = await quickSend.matchBoundPeople(
            knownPersonIDs: knownIDs,
            loadImage: { cachedImage },
            isManualSelectionActive: { manualFlag.isManual }
        )
        guard !Task.isCancelled, activePhotoID == photoIDForMatch, let resolution = outcome.resolution else { return }
        let namesByID = Dictionary(uniqueKeysWithValues: (people?.people ?? []).map { ($0.id, $0.name) })
        let matchedNames = resolution.matchedPersonIDs.compactMap { namesByID[$0] }
        initial = quickSendState ?? initial
        if initial.applyAutomaticMatch(resolution: resolution, matchedNames: matchedNames) {
            quickSendState = initial
        }
    }

    private func syncQuickSendOptions(selecting target: DailyRecipient? = nil) {
        guard let quickSend = daily?.quickSend else { return }
        var state = resolvedQuickSendState
        let myInit = myName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "M"
        let partnerInit = partnerName.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? "P"
        let couple = DailyRecipientOption(recipient: .couple, name: String(localized: "Us", table: "Recent"), kind: .couple, memberCount: 2, avatarInitials: [myInit, partnerInit])
        state.updateAvailableOptions(hasPartnerShare: hasPartnerShareForQuickSend, coupleOption: couple, circles: quickSend.circles.map(\.asOption))
        if let target {
            state.setManualRecipients([target])
            quickSendManualFlag.setManual(true)
        }
        quickSendState = state
    }

    /// The library photo whose words are sent; nil for a Recent photo's own.
    private func sendingPhotoID(fromSheet: Bool) -> String? {
        boxSittings.sending(
            shown: isLocalOnlyPhoto ? nil : ownWritingTargetID,
            fromSheet: fromSheet,
            isOpen: { actions.isWriting(photoID: $0) }
        )
    }

    private func triggerQuickSend(fromSheet: Bool = false) {
        let state = resolvedQuickSendState
        if state.showsCheckmark {
            isEditorFocused = false
            keepUnsentWords()
            commitWritingIfNeeded(settleToReading: true)
            return
        }
        if state.requiresPickerBeforeSend {
            isShowingRecipientPicker = true
            isEditorFocused = false
            return
        }
        guard let quickSend = daily?.quickSend else { return }
        quickSendErrorMessage = nil
        let writtenID: String? = sendingPhotoID(fromSheet: fromSheet)
        let remark = writtenID.map { actions.memoryText(for: $0) } ?? localDraftText
        let targets = state.fanOutTargets
        guard !targets.isEmpty else { isShowingRecipientPicker = true; return }
        let capturedID = activePhotoID
        let draft = DailySendDraft(
            recipients: targets,
            remarkText: remark,
            placeName: activeLibraryPhoto?.placeHint,
            captureDate: activeLibraryPhoto?.date ?? activeDeckPhoto?.date,
            photosLocalIdentifier: capturedID,
            otherPhotoIDs: samePhotoIDs.subtracting([capturedID]).sorted(),
            authorDisplayName: AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName)
        )
        let names = state.selectedSharedOptions.map(\.name)
        let initials = WritingQuickSendActions.bannerAvatarInitials(for: state.selectedSharedOptions)
        let viewport = WritingComposerMetrics.mediaViewportDimensions(
            screenWidth: Double(fixedWindowSize.width), screenHeight: Double(fixedWindowSize.height)
        )
        let source = DailySendImageSource.photo(
            id: capturedID,
            longEdgePixels: PhoneThumbnails.quantizedScreenLongEdge(
                for: CGSize(width: viewport.width, height: viewport.height), scale: displayScale
            ),
            deck: localDeck, thumbnails: thumbnails, shelf: shelf
        )
        switch quickSend.enqueueSend(
            draft: draft, imageSource: source,
            recipientNames: names, avatarInitials: initials,
            hasPartnerShare: hasPartnerShareForQuickSend
        ) {
        case .success(let item):
            didSendDailyQuickSend = true
            // The new draft carries the words given back, edited or not.
            quickSend.discardUnsentWords(
                draftIDs: writtenID.map { actions.unsentDraftIDs(for: $0) } ?? localUnsentWords?.draftIDs ?? []
            )
            let ownTextBefore: String = localWordsBeforeBox ?? localUnsentWords?.previous ?? localDraftBaseline
            localUnsentWords = nil
            isDismissing = true
            isEditorFocused = false
            if writtenID == nil {
                localAutosaveTask?.cancel()
                localAutosaveTask = nil
                // A pause in typing already saved the words with the photo.
                // Take them out again, as `discardWritingForDailyQuickSend`
                // does: that draft becomes a memory once the photo is imported.
                if let localDeck, let deckPhoto = activeDeckPhoto,
                   localWordsBeforeBox != nil || hasSavedDraftInSitting || localDeck.hasUnfinishedDraft(for: deckPhoto) {
                    localDeck.saveDraft(
                        ownTextBefore, for: deckPhoto, stage: .takenBack, openedWith: ownTextBefore, actions: actions
                    )
                }
            }
            // All of this box goes, also from a photo that left meanwhile.
            actions.takeBackAfterDailySend(
                of: remark, photoIDs: Set(boxSittings.photoIDs + [writtenID].compactMap { $0 })
            ) { (words: String, photoID: String) in
                quickSend.keepWordsLeftOut(words, photoID: photoID, otherPhotoIDs: samePhotoIDs)
            }
            boxSittings.begin(on: nil)
            if isLocalOnlyPhoto, let localDeck {
                router.retainRecentLocalDeckForUndo(localDeck, draftID: item.id)
            }
            sentPlaneTrigger += 1
            dismiss()
        case .failure(let error):
            boxSittings.sendFailed(on: writtenID)
            quickSendErrorMessage = WritingQuickSendActions.failureMessage(for: error)
            if error == .invalidRecipients {
                isShowingRecipientPicker = true
                isEditorFocused = false
            }
        }
    }

    /// Puts words of a daily send that never went out back into the box.
    private func giveBackUnsentWords() {
        guard let unsent = daily?.quickSend?.unsentWords(forPhotoIDs: samePhotoIDs), !unsent.isEmpty else { return }
        let saved: String
        if isLocalOnlyPhoto {
            guard localUnsentWords == nil, localDraftText == localDraftBaseline else { return }
            saved = localDraftText
            let draft: String = UnsentDailyWords.draft(saved: saved, unsent: unsent.map(\.text)) ?? saved
            localUnsentWords = (draftIDs: Set(unsent.map(\.id)), given: draft, previous: saved)
            localDraftText = draft
            localDraftBaseline = draft
        } else {
            let targetID: String = ownWritingTargetID
            guard actions.unsentDraftIDs(for: targetID).isEmpty else { return }
            saved = actions.memoryText(for: targetID)
            actions.giveBackUnsentWords(unsent.map { (id: $0.id, text: $0.text) }, for: targetID)
            guard !actions.unsentDraftIDs(for: targetID).isEmpty else { return }
        }
        // Words written for a friend circle must not come back aimed at the
        // default recipient, the partner.
        let recipients = UnsentDailyWords.recipients(saved: saved, unsent: unsent.map { (text: $0.text, recipients: $0.recipients) })
        unsentWordsRecipients = recipients
        var state = resolvedQuickSendState
        state.setManualRecipients(recipients)
        quickSendManualFlag.setManual(true)
        quickSendState = state
    }

    private var pageStateChanges: WritingPageStateChanges {
        WritingPageStateChanges(
            commentTarget: focusedCommentTarget,
            undoneDraftID: daily?.quickSend?.lastRestoredDraft?.id,
            isPhotoZoomed: isPhotoZoomed,
            isChromeHidden: isChromeHidden,
            showsVersions: presentingVersions != nil,
            onZoomStateChange: { syncZoomSessionState() },
            onUndoneDraft: { showUndoneWordsIfAlreadyOpen() }
        )
    }

    /// Undo opens the photo of the send. When this page is that photo's and
    /// already on top, nothing is opened and the words come back here.
    private func showUndoneWordsIfAlreadyOpen() {
        guard !isDismissing, let undoneID = daily?.quickSend?.lastRestoredDraft?.photosLocalIdentifier,
              router.rootPath.last == PhoneRoute.photo(photoID, memoryID: memoryID, opensForWriting: opensForWriting),
              undoneID == photoID || samePhotoIDs.contains(undoneID) else { return }
        if !samePhotoIDs.contains(undoneID) { switchToPhoto(undoneID) }
        if mode == .typing { giveBackUnsentWords() } else { startEditing() }
    }

    /// Every ID this photo goes by: on the Recent page it is the system
    /// photo's, in chapters and Moments the library's.
    private var samePhotoIDs: Set<String> {
        let info: PhoneMediaPlaybackInfo? = activeLibraryPhotoID.flatMap { actions.mediaPlaybackInfo(for: $0) }
        let deckCloudID: String? = activeDeckPhoto.flatMap { localDeck?.cloudIdentifier(for: $0) }
        let ids: [String?] = [
            activePhotoID, activeLibraryPhotoID, ownWritingTargetID,
            info?.photosLocalIdentifier, info?.photosCloudIdentifier, deckCloudID,
        ]
        return Set(ids.compactMap { $0 }.filter { !$0.isEmpty })
    }

    private var untouchedLocalUnsentWords: (draftIDs: Set<String>, given: String, previous: String)? {
        guard let localUnsentWords, !draftHasUnsavedEdits, localDraftText == localUnsentWords.given else { return nil }
        return localUnsentWords
    }

    /// The checkmark keeps words given back with the photo, typed on or not.
    private func keepUnsentWords() {
        actions.keepUnsentWords(for: ownWritingTargetID)
        guard let words = untouchedLocalUnsentWords else { return }
        localDraftBaseline = words.previous
        draftHasUnsavedEdits = true
    }

    private func presentExternalShareCard() {
        guard let quickSend = daily?.quickSend,
              let image = currentDisplayUIImage(for: activePhotoID) else { return }
        let remark = sendingPhotoID(fromSheet: true).map { actions.memoryText(for: $0) } ?? localDraftText
        let content = DailyShareCardContent(
            remarkText: remark,
            placeName: activeLibraryPhoto?.placeHint,
            dateText: (activeLibraryPhoto?.date ?? activeDeckPhoto?.date)?.formatted(date: .abbreviated, time: .omitted),
            authorName: AuthorNames.label(isOwn: true, myName: myName, partnerName: partnerName)
        )
        Task { @MainActor in
            let jpeg: Data? = await Task.detached(priority: .userInitiated) {
                image.jpegData(compressionQuality: 0.9)
            }.value
            guard let jpeg, let cardData = await quickSend.renderExternalShareCard(imageData: jpeg, content: content) else { return }
            let cardURL: URL? = await Task.detached(priority: .userInitiated) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("Moments-Card-\(UUID().uuidString).jpg")
                do { try cardData.write(to: url, options: .atomic); return url } catch { return nil }
            }.value
            if let cardURL { externalShareItems = [cardURL] }
        }
    }

    private func currentDisplayUIImage(for id: String) -> UIImage? {
        if let local = localDeck?.makeImageLoader(thumbnails: thumbnails, shelf: shelf).bestCachedImage(id) { return local }
        let libraryID = localDeck?.libraryPhotoID(for: id, in: shelf) ?? id
        return thumbnails.bestCachedImage(for: libraryID)
    }
}

private struct DraftSavedToken: Equatable {
    let photoID: String
    let count: Int
}

/// Part of the page's `onChange` reactions, outside `WritingPage.body`: its
/// chain of modifiers is as long as the compiler can check in time.
private struct WritingPageStateChanges: ViewModifier {
    let commentTarget: CommentsComposerTarget?
    let undoneDraftID: String?
    let isPhotoZoomed: Bool
    let isChromeHidden: Bool
    let showsVersions: Bool
    let onZoomStateChange: () -> Void
    let onUndoneDraft: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: commentTarget) { onZoomStateChange() }
            .onChange(of: undoneDraftID) { onUndoneDraft() }
            .onChange(of: isPhotoZoomed) { onZoomStateChange() }
            .onChange(of: isChromeHidden) { onZoomStateChange() }
            .onChange(of: showsVersions) { onZoomStateChange() }
    }
}

/// Attaches the UIKit pull-down dismiss gesture ONLY on non-zoom
/// `NavigationStack` routes (`ChapterRead`, `Recent`, deep links). Photos
/// opened from the Moments grid rely on iOS's system `.zoom` interactive
/// dismissal instead so there are no competing vertical pan recognizers.
private struct WritingFallbackDismissGestureModifier: ViewModifier {
    let isEnabled: Bool
    let gesture: PhotoDismissPanGesture

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.gesture(gesture)
        } else {
            content
        }
    }
}

/// Transparent UIKit hit-test lane along the leading edge of `WritingPage`
/// (sibling above the horizontal photo pager, below top/bottom chrome) so
/// leading-edge interactive pop gestures receive touches outside the
/// horizontal `UIScrollView`.
private struct WritingLeadingEdgePopLane: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Optional full-screen warm-paper sheet launched from the Claude-style floating
/// capsule's expand button (`writing.composer.expand`) for long multi-paragraph
/// reflections, bound directly to the same live draft. Closing the sheet
/// automatically saves and triggers AI organizing without a Done button.
private struct WritingExpandedComposerSheet: View {
    @Binding var text: String

    @Environment(\.dismiss) private var dismiss
    @State private var path: [Int] = []
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        PhoneNavigationSheet(path: $path) {
            PhoneSheetPage {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .scrollContentBackground(.hidden)
                        .focused($isFocused)
                        .frame(minHeight: 280)
                        .accessibilityIdentifier("writing.expanded.editor")

                    if text.isEmpty {
                        Text("Write a memory…")
                            .font(PaperType.memory)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .padding(12)
                .background(Paper.well, in: shape)
            }
            .navigationTitle("Memory")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        dismiss()
                    }
                    .accessibilityIdentifier("writing.expanded.close")
                }
            }
        } destination: { _ in
            EmptyView()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.expanded.sheet")
        .onAppear {
            isFocused = true
        }
    }
}

/// Determines which photos `WritingPage` pages through horizontally, matching
/// the entry surface (Apple Photos parity item #7):
/// - Direct tap from the Moments grid pages across the entire library in
///   Moments grid order (crossing chapter boundaries).
/// - Opening from a chapter (Chapters tab, ChapterRead inside Moments, Recent,
///   or a deep link) pages within that chapter.
enum WritingPagingScope: Equatable, Sendable {
    case momentsGrid
    case chapter

    static func resolve(tab: PhoneTab, path: [PhoneRoute]) -> WritingPagingScope {
        guard tab == .moments else { return .chapter }
        let hasChapterInPath: Bool = path.contains { (route: PhoneRoute) in
            if case .chapter = route { return true }
            return false
        }
        return hasChapterInPath ? .chapter : .momentsGrid
    }
}

/// Holds synchronous UIKit gesture-state closures from `PhonePhotoPagerView`
/// without triggering SwiftUI body recomputation, so `PhotoDismissPanGesture`
/// checks the live pinch/zoom state on both Reduce Motion and `NavigationStack`
/// routes.
@MainActor
private final class WritingLiveGestureProviders {
    var isPinching: (() -> Bool)?
    var isZoomed: (() -> Bool)?
    var hasMultipleTouches: (() -> Bool)?
}

/// Attaches a passive window-level `PhoneActiveTouchCounterRecognizer` on
/// `NavigationStack` routes (`zoomSession == nil`) so two-finger pinches whose
/// lower finger touches the floating bottom card still report multi-touch and
/// never trigger `PhotoDismissPanGesture`.
private struct WritingWindowTouchObserver: UIViewRepresentable {
    let onProviderReady: (@escaping () -> Bool) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        let counter = view.touchCounter
        onProviderReady {
            counter.hasMultipleTouches || counter.hadMultipleTouchesInCurrentSequence
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        let counter = uiView.touchCounter
        onProviderReady {
            counter.hasMultipleTouches || counter.hadMultipleTouchesInCurrentSequence
        }
    }

    static func dismantleUIView(_ uiView: ObserverView, coordinator: ()) {
        uiView.detach()
    }

    final class ObserverView: UIView {
        let touchCounter = PhoneActiveTouchCounterRecognizer()
        private weak var attachedWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if attachedWindow !== window {
                attachedWindow?.removeGestureRecognizer(touchCounter)
                attachedWindow = window
                window?.addGestureRecognizer(touchCounter)
            }
        }

        func detach() {
            attachedWindow?.removeGestureRecognizer(touchCounter)
            attachedWindow = nil
        }
    }
}

/// Snapshots the visible Moments result set (including active filters or search
/// queries) when `WritingPage` opens and memoizes both shelf-existence pruning
/// and the fallback `MomentsGridProjection.allGridPhotoIDs(from:)` across
/// SwiftUI body evaluations so paging stays O(1) and never expands back to the
/// full library when `shelf.revision` bumps after writing a memory.
@MainActor
final class WritingMomentsPhotoIDsCache {
    private var lockedDisplayedIDs: [String]?
    private var lockedDisplayedIDSet: Set<String> = []
    private var lastPrunedRevision: Int = -1
    private var lastPrunedCardCount: Int = -1
    private var lastPrunedShelfBuilt = false
    private var prunedLockedIDs: [String] = []
    private var prunedLockedIDSet: Set<String> = []

    private var lastRevision: Int = -1
    private var lastCardCount: Int = -1
    private var cachedIDs: [String] = []
    private var cachedIDSet: Set<String> = []

    func resolve(
        revision: Int,
        cardCount: Int,
        isShelfBuilt: Bool,
        activePhotoID: String,
        displayedPhotoIDs: () -> [String]?,
        photoExists: (String) -> Bool,
        allGridPhotoIDs: () -> [String]
    ) -> [String]? {
        if lockedDisplayedIDs == nil, let displayed = displayedPhotoIDs() {
            lock(displayed)
        }
        if let locked = lockedDisplayedIDs {
            let pruned = prunedLocked(
                locked,
                revision: revision,
                cardCount: cardCount,
                isShelfBuilt: isShelfBuilt,
                photoExists: photoExists
            )
            if pruned.idSet.contains(activePhotoID) {
                return pruned.ids
            }
            if lockedDisplayedIDSet.contains(activePhotoID) {
                return [activePhotoID]
            }
            // Active photo jumped outside the previous locked scope (for example,
            // tapping another tile during zoom dismissal): re-lock against the
            // current Moments scope if available.
            resetLockedScope()
            if let displayed = displayedPhotoIDs() {
                lock(displayed)
                let refreshed = prunedLocked(
                    displayed,
                    revision: revision,
                    cardCount: cardCount,
                    isShelfBuilt: isShelfBuilt,
                    photoExists: photoExists
                )
                if refreshed.idSet.contains(activePhotoID) {
                    return refreshed.ids
                }
            }
        }
        let cached = lookup(revision: revision, cardCount: cardCount, build: allGridPhotoIDs)
        return cached.idSet.contains(activePhotoID) ? cached.ids : nil
    }

    func lookup(revision: Int, cardCount: Int, build: () -> [String]) -> (ids: [String], idSet: Set<String>) {
        if lastRevision == revision && lastCardCount == cardCount {
            return (cachedIDs, cachedIDSet)
        }
        let ids: [String] = build()
        lastRevision = revision
        lastCardCount = cardCount
        cachedIDs = ids
        cachedIDSet = Set(ids)
        return (cachedIDs, cachedIDSet)
    }

    private func lock(_ ids: [String]) {
        lockedDisplayedIDs = ids
        lockedDisplayedIDSet = Set(ids)
        lastPrunedRevision = -1
        lastPrunedCardCount = -1
        lastPrunedShelfBuilt = false
        prunedLockedIDs = []
        prunedLockedIDSet = []
    }

    private func resetLockedScope() {
        lockedDisplayedIDs = nil
        lockedDisplayedIDSet = []
        lastPrunedRevision = -1
        lastPrunedCardCount = -1
        lastPrunedShelfBuilt = false
        prunedLockedIDs = []
        prunedLockedIDSet = []
    }

    private func prunedLocked(
        _ locked: [String],
        revision: Int,
        cardCount: Int,
        isShelfBuilt: Bool,
        photoExists: (String) -> Bool
    ) -> (ids: [String], idSet: Set<String>) {
        if lastPrunedRevision == revision && lastPrunedCardCount == cardCount && lastPrunedShelfBuilt == isShelfBuilt {
            return (prunedLockedIDs, prunedLockedIDSet)
        }
        let ids: [String] = isShelfBuilt ? locked.filter(photoExists) : locked
        lastPrunedRevision = revision
        lastPrunedCardCount = cardCount
        lastPrunedShelfBuilt = isShelfBuilt
        prunedLockedIDs = ids
        prunedLockedIDSet = Set(ids)
        return (prunedLockedIDs, prunedLockedIDSet)
    }
}

/// As tall as its one child wants to be, up to `maxHeight`. The child is the
/// same view at every height, so a focused text field in it stays focused.
struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal: CGSize = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Legacy panel height calculations retained solely for backwards compatibility
/// with existing unit tests (`PhoneUIAndA11yRTLW6cTests`).
/// `WritingPage` (Item 106 M2) now sizes its bottom overlay via single-pass
/// `CappedHeightLayout` + `WritingComposerMetrics` without self-measuring state loops.
enum WritingPanelMetrics {
    static func maxPanelHeight(containerHeight: CGFloat) -> CGFloat {
        max(220, containerHeight - PhoneMetrics.control - 36)
    }

    static func maxScrollContentHeight(
        containerHeight: CGFloat,
        isTyping: Bool,
        isShowingPlaceDescription: Bool,
        isAccessibilitySize: Bool
    ) -> CGFloat {
        let topSafeInnerCap: CGFloat = max(180, maxPanelHeight(containerHeight: containerHeight) - 34)
        if isTyping || isShowingPlaceDescription || isAccessibilitySize {
            return topSafeInnerCap
        }
        return min(topSafeInnerCap, max(180, containerHeight * 0.48))
    }

    static func resolvedScrollHeight(measuredContentHeight: CGFloat, maxContentHeight: CGFloat) -> CGFloat? {
        guard measuredContentHeight > 0 else { return nil }
        return min(measuredContentHeight, maxContentHeight)
    }
}
