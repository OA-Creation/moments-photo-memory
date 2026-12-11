import MomentsCore
import SwiftUI

/// One photo full-screen with its memories, where this person writes theirs
/// (mock-ups B1–B3, C10, N4 and motion E1–E4). A notification about a memory
/// opens here with `memoryID` set; opening an unwritten photo lands straight
/// in typing mode.
struct WritingPage: View {
    let photoID: String
    let memoryID: String?

    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneRouter.self) private var router
    @Environment(\.writingSupplementary) private var writingSupplementary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @Namespace private var aiBadgeNamespace

    @State private var currentPhotoID: String?
    @State private var mode: WritingPageMode = .reading
    @State private var configuredPhotoID: String?
    @State private var draftHasUnsavedEdits = false
    @State private var hasSavedDraftInSitting = false
    @State private var lastFinishedCount = 0
    @State private var sentPlaneTrigger = 0
    @State private var photoBrightness: Double?
    @State private var isShowingPlaceDescription = false
    @State private var skipNextPlaceAnimation = false
    @State private var presentingVersions: WritingMemoryVersionHistory?
    @State private var activeCommentTarget: CommentsComposerTarget?
    @State private var focusedNotificationKey: String?

    @State private var backShown = false
    @State private var trailingShown = false
    @State private var panelShown = false

    @State private var dragTranslationY: CGFloat = 0
    @State private var pagingDragOffsetX: CGFloat = 0
    @State private var activeDragAxis: PhoneMediaViewerGesturePolicy.DragAxis?
    @State private var crossedCloseThreshold = false
    @State private var favoritePulse = false
    @State private var panelScrollContentHeight: CGFloat = 0

    // Fullscreen viewing, pinch-to-zoom, and native media playback (A-12).
    @State private var isChromeHidden = false
    @State private var zoomScale: CGFloat = 1.0
    @State private var liveMagnification: CGFloat = 1.0
    @State private var zoomOffset: CGSize = .zero
    @State private var livePanOffset: CGSize = .zero
    @State private var playbackInfo: PhoneMediaPlaybackInfo?
    @State private var playbackMode: PhoneMediaPlaybackMode = .stillPhoto
    @State private var videoController = PhoneVideoPlaybackController()
    @State private var livePhotoLoader = PhoneLivePhotoLoader()
    @State private var livePhotoPlayTrigger = 0
    @State private var isLivePhotoPlaying = false

    @FocusState private var isEditorFocused: Bool
    @FocusState private var focusedCommentTarget: CommentsComposerTarget?

    private var activePhotoID: String {
        shelf.primaryPhotoID(for: currentPhotoID ?? photoID)
    }

    /// True target `MediaItem.id` for own-memory edits/writes: updates an
    /// existing own memory on whichever folded item owns it, and writes a
    /// brand-new own memory to `activePhotoID` (the primary item).
    private var ownWritingTargetID: String {
        shelf.ownWritingTargetPhotoID(for: activePhotoID)
    }

    private var activeMemoryID: String? {
        let initialCanonical = shelf.primaryPhotoID(for: photoID)
        return (activePhotoID == photoID || activePhotoID == initialCanonical) ? memoryID : nil
    }

    private var effectiveZoomScale: CGFloat {
        PhoneMediaViewerGesturePolicy.clampedScale(zoomScale * liveMagnification)
    }

    private var isImmersiveFullscreen: Bool {
        mode == .reading && (isChromeHidden || PhoneMediaViewerGesturePolicy.isZoomed(effectiveZoomScale))
    }

    private var chapterPhotoIDs: [String] {
        guard let chapterID = shelf.chapterID(containingPhoto: activePhotoID),
              let chapter = shelf.chapter(id: chapterID) else {
            return [activePhotoID]
        }
        let ids: [String] = chapter.orderedItems.map(\.id)
        return ids.isEmpty ? [activePhotoID] : ids
    }

    var body: some View {
        let _ = shelf.cards
        let currentID: String = activePhotoID
        let writingTargetID: String = ownWritingTargetID
        let photo: TimelineItemSnapshot? = shelf.photo(id: currentID)
        let memories: [WritingMemoryItem] = orderedMemories(for: photo)
        let isFavorite: Bool = shelf.foldedPhotoIDs(for: currentID).contains { actions.isFavorite(photoID: $0) }
        let dragScale: CGFloat = reduceMotion ? 1 : CGFloat(PhotoDismissDrag.scale(for: Double(dragTranslationY)))
        let dragOpacity: Double = PhotoDismissDrag.backdropOpacity(for: Double(dragTranslationY))
        let fullscreen: Bool = isImmersiveFullscreen

        GeometryReader { (rootProxy: GeometryProxy) in
            ZStack {
                (fullscreen ? Paper.shadow : Paper.canvas)
                    .opacity(dragOpacity)
                    .ignoresSafeArea()
                    .animation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion), value: fullscreen)

                if fullscreen, photo != nil {
                    // Immersive fullscreen viewer (Item 90 Option 1): full-screen
                    // uncropped `.scaledToFit()` photo/video with pinch-to-zoom,
                    // zoomed panning, horizontal paging, and pull-down dismiss.
                    GeometryReader { (proxy: GeometryProxy) in
                        interactiveMediaStage(
                            photoID: currentID,
                            viewportSize: proxy.size,
                            backgroundTone: Paper.shadow,
                            dragScale: dragScale
                        )
                        .overlay(alignment: .bottom) {
                            if case .playableVideo = playbackMode {
                                PhoneVideoControlsBar(
                                    isPlaying: videoController.isPlaying,
                                    isMuted: videoController.isMuted,
                                    durationText: PhoneMediaDurationFormat.text(for: playbackInfo?.duration),
                                    onTogglePlayPause: { videoController.togglePlayPause() },
                                    onToggleMute: { videoController.toggleMute() }
                                )
                                .padding(.bottom, 32)
                                .opacity(dragTranslationY > 0 ? max(0, 1 - Double(dragTranslationY) / PhotoDismissDrag.dismissDistance) : 1)
                            }
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .ignoresSafeArea()
                } else {
                    // Default Option-1 layout: top bar + uncropped `.scaledToFit()`
                    // upper media viewport + warm-paper memory & comments panel below.
                    VStack(spacing: 10) {
                        topBar(isFavorite: isFavorite, hasPhoto: photo != nil)
                            .padding(.horizontal, PhoneMetrics.screenInset)
                            .padding(.top, 8)

                        if let photo {
                            if mode == .typing {
                                let headerHeight: CGFloat = WritingMediaLayoutMetrics.typingHeaderHeight(
                                    containerHeight: rootProxy.size.height,
                                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                                )
                                GeometryReader { (mediaProxy: GeometryProxy) in
                                    interactiveMediaStage(
                                        photoID: currentID,
                                        viewportSize: mediaProxy.size,
                                        backgroundTone: Paper.canvas,
                                        dragScale: dragScale
                                    )
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: headerHeight)
                                .padding(.horizontal, PhoneMetrics.screenInset)
                            } else {
                                GeometryReader { (mediaProxy: GeometryProxy) in
                                    interactiveMediaStage(
                                        photoID: currentID,
                                        viewportSize: mediaProxy.size,
                                        backgroundTone: Paper.canvas,
                                        dragScale: dragScale
                                    )
                                    .overlay(alignment: .bottom) {
                                        if case .playableVideo = playbackMode {
                                            PhoneVideoControlsBar(
                                                isPlaying: videoController.isPlaying,
                                                isMuted: videoController.isMuted,
                                                durationText: PhoneMediaDurationFormat.text(for: playbackInfo?.duration),
                                                onTogglePlayPause: { videoController.togglePlayPause() },
                                                onToggleMute: { videoController.toggleMute() }
                                            )
                                            .padding(.bottom, 10)
                                            .opacity(dragTranslationY > 0 ? max(0, 1 - Double(dragTranslationY) / PhotoDismissDrag.dismissDistance) : 1)
                                            .transition(.opacity)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }

                            bottomPanel(
                                photo: photo,
                                memories: memories,
                                containerHeight: rootProxy.size.height
                            )
                            .padding(.horizontal, PhoneMetrics.screenInset)
                            .padding(.bottom, 10)
                            .offset(y: panelShown || reduceMotion ? 0 : 48)
                            .opacity(panelShown ? 1 : 0)
                            .opacity(dragTranslationY > 0 ? max(0, 1 - Double(dragTranslationY) / PhotoDismissDrag.dismissDistance) : 1)
                        } else if !shelf.isBuilt {
                            Spacer(minLength: 0)
                            WaitingIndicator()
                            Spacer(minLength: 0)
                        } else {
                            unavailablePhotoState
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(width: rootProxy.size.width, height: rootProxy.size.height)
                }
            }
            .task(id: "\(currentID)|\(shelf.revision)") {
                await resolveMediaPlayback(for: currentID, screenSize: rootProxy.size)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .phoneInteractivePopEnabled()
        .tint(Paper.accent)
        .phoneFeedback(.memorySent, trigger: sentPlaneTrigger)
        .phoneFeedback(.closeThreshold, crossed: crossedCloseThreshold)
        .onAppear {
            configureIfNeeded(photo: shelf.photo(id: activePhotoID))
        }
        .onChange(of: photoID) { (_: String, updated: String) in
            if currentPhotoID != nil, currentPhotoID != updated {
                switchToPhoto(updated)
            }
        }
        .onChange(of: shelf.photo(id: activePhotoID)?.id) {
            configureIfNeeded(photo: shelf.photo(id: activePhotoID))
        }
        .onDisappear {
            videoController.stop()
            livePhotoLoader.stop()
            actions.leaveWriting(for: ownWritingTargetID)
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase != .active {
                videoController.pause()
                actions.saveDraft(for: ownWritingTargetID)
            }
        }
        .onChange(of: actions.draftSavedCount[writingTargetID] ?? 0) { (old: Int, new: Int) in
            if new > old {
                withAnimation(Motion.fadeIn) {
                    draftHasUnsavedEdits = false
                    hasSavedDraftInSitting = true
                }
            }
        }
        .task {
            await playEntrance()
        }
        .sheet(item: $presentingVersions) { (history: WritingMemoryVersionHistory) in
            EarlierVersionsSheet(history: history)
        }
    }

    private func interactiveMediaStage(
        photoID: String,
        viewportSize: CGSize,
        backgroundTone: Color,
        dragScale: CGFloat
    ) -> some View {
        let totalZoomOffset = PhoneMediaViewerGesturePolicy.clampedPanOffset(
            proposed: CGSize(
                width: zoomOffset.width + livePanOffset.width,
                height: zoomOffset.height + livePanOffset.height
            ),
            containerSize: viewportSize,
            scale: effectiveZoomScale
        )
        return ZStack {
            mediaBackdrop(photoID: photoID, screenSize: viewportSize, backgroundTone: backgroundTone)
                .scaleEffect(effectiveZoomScale * dragScale)
                .offset(
                    x: totalZoomOffset.width + pagingDragOffsetX,
                    y: totalZoomOffset.height + dragTranslationY
                )
                .contentShape(Rectangle())
                .highPriorityGesture(doubleTapZoomGesture)
                .simultaneousGesture(pinchZoomGesture)
                .gesture(backdropDragGesture(containerSize: viewportSize))
                .onTapGesture {
                    handleBackdropSingleTap()
                }

            if videoController.isLoading {
                WaitingIndicator(
                    explanation: videoController.isDownloadingFromICloud
                        ? String(localized: "Getting the original from iCloud")
                        : nil
                )
                .allowsHitTesting(false)
            }

            PhonePaperPlaneSent(trigger: sentPlaneTrigger, brightness: photoBrightness)
        }
        .frame(width: viewportSize.width, height: viewportSize.height)
    }

    @ViewBuilder
    private func mediaBackdrop(photoID: String, screenSize: CGSize, backgroundTone: Color) -> some View {
        ZStack {
            WritingPhotoBackdrop(
                photoID: photoID,
                screenSize: screenSize,
                backgroundTone: backgroundTone,
                onBrightnessChange: { (brightness: Double?) in
                    photoBrightness = brightness
                }
            )

            switch playbackMode {
            case .playableVideo:
                if let player = videoController.player {
                    PhoneVideoPlayerLayerView(player: player)
                        .frame(width: screenSize.width, height: screenSize.height)
                        .clipped()
                }
            case .playableLivePhoto:
                if let livePhoto = livePhotoLoader.livePhoto {
                    PhoneLivePhotoPlayerView(
                        livePhoto: livePhoto,
                        isMuted: PhoneMediaAudioSessionController.defaultIsMuted,
                        playTrigger: livePhotoPlayTrigger,
                        onPlaybackChange: { (playing: Bool) in
                            isLivePhotoPlaying = playing
                        }
                    )
                    .frame(width: screenSize.width, height: screenSize.height)
                    .clipped()
                }
            case .stillPhoto, .previewOnlyVideo:
                EmptyView()
            }
        }
    }

    private func resolveMediaPlayback(for id: String, screenSize: CGSize) async {
        videoController.stop()
        livePhotoLoader.stop()
        isLivePhotoPlaying = false

        let info: PhoneMediaPlaybackInfo? = actions.mediaPlaybackInfo(for: id)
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
            let pixels = PhoneThumbnails.pixelSize(for: screenSize, scale: displayScale)
            livePhotoLoader.load(
                localIdentifier: assetLocalID,
                targetSize: CGSize(width: max(1, pixels.width), height: max(1, pixels.height))
            )
        case .stillPhoto, .previewOnlyVideo:
            break
        }
    }

    // MARK: Top glass controls

    private func topBar(isFavorite: Bool, hasPhoto: Bool) -> some View {
        let showBackImmediately: Bool = !hasPhoto && shelf.isBuilt
        return HStack(spacing: 12) {
            PhoneGlassButton("Back", symbol: "chevron.backward", glass: .regular, iconOnly: true) {
                videoController.stop()
                livePhotoLoader.stop()
                actions.leaveWriting(for: ownWritingTargetID)
                dismiss()
            }
            .accessibilityIdentifier("writing.back")
            .scaleEffect(backShown || showBackImmediately || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
            .opacity(backShown || showBackImmediately ? 1 : 0)

            Spacer(minLength: 0)

            if hasPhoto, mode == .reading {
                mediaStatusPill
                    .opacity(backShown ? 1 : 0)
            }

            Spacer(minLength: 0)

            if hasPhoto {
                trailingControl(isFavorite: isFavorite)
                    .scaleEffect(trailingShown || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
                    .opacity(trailingShown ? 1 : 0)
            }
        }
    }

    @ViewBuilder
    private var mediaStatusPill: some View {
        switch playbackMode {
        case .previewOnlyVideo:
            PhoneVideoPreviewOnlyPill()
        case .playableLivePhoto:
            PhoneLivePhotoBadgeButton(isPlaying: isLivePhotoPlaying) {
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
                        actions.leaveWriting(for: ownWritingTargetID)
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
    private func trailingControl(isFavorite: Bool) -> some View {
        switch mode {
        case .typing:
            PhoneGlassButton("Done", glass: .prominent) {
                finishWriting()
            }
            .accessibilityIdentifier("writing.done")
        case .reading:
            let favoriteKey: LocalizedStringKey = isFavorite ? "Unfavorite" : "Favorite"
            PhoneGlassButton(
                favoriteKey,
                symbol: isFavorite ? "heart.fill" : "heart",
                glass: .regular,
                iconOnly: true
            ) {
                toggleFavorite()
            }
            .scaleEffect(favoritePulse && !reduceMotion ? 1.15 : 1)
            .accessibilityIdentifier("writing.favorite")
            .accessibilityAddTraits(isFavorite ? .isSelected : [])
        }
    }

    // MARK: Bottom glass panel

    private func bottomPanel(
        photo: TimelineItemSnapshot,
        memories: [WritingMemoryItem],
        containerHeight: CGFloat
    ) -> some View {
        let currentID: String = activePhotoID
        let writingTargetID: String = ownWritingTargetID
        let supplementary: WritingSupplementaryData = Self.mergedSupplementary(
            primaryID: currentID,
            counterpartIDs: shelf.counterpartIDs(for: currentID),
            lookup: writingSupplementary
        )
        let fix: PhotoNoteService.PlaceFix? = actions.placeFix(for: writingTargetID) ?? actions.placeFix(for: currentID)
        let placeState: WritingPlaceBannerState = WritingAIStateLayout.placeState(
            photoID: currentID,
            basePlace: photo.placeHint,
            placeFixNoteID: fix?.noteID,
            placeFixWrittenName: fix?.writtenName,
            correctedFromOverride: supplementary.correctedFrom,
            description: supplementary.placeDescription
        )
        let aiBadge: WritingAIStatusBadge = WritingAIStateLayout.statusBadge(
            aiEnabled: aiEnabled,
            isOrganizing: actions.isOrganizingMemory(for: writingTargetID) || actions.isOrganizingMemory(for: currentID),
            placeState: placeState
        )
        let aiReminder: WritingAIReminderPresentation? = WritingAIStateLayout.reminder(
            aiEnabled: aiEnabled,
            failure: actions.organizeReminder(for: writingTargetID) ?? actions.organizeReminder(for: currentID)
        )
        let dateText: String = photo.date?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? ""
        let maxPanelHeight: CGFloat = WritingPanelMetrics.maxPanelHeight(containerHeight: containerHeight)
        let maxScrollHeight: CGFloat = WritingPanelMetrics.maxScrollContentHeight(
            containerHeight: containerHeight,
            isTyping: mode == .typing,
            isShowingPlaceDescription: isShowingPlaceDescription && mode == .reading,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        let arrival: CommentsNotificationArrival? = mode == .reading
            ? CommentsArrivalResolver.notificationArrival(
                photo: photo,
                openedMemoryID: activeMemoryID,
                router: router,
                actions: actions
            )
            : nil

        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                WritingPlaceMetadataRow(
                    placeState: placeState,
                    dateText: dateText,
                    isShowingDescription: isShowingPlaceDescription && mode == .reading,
                    skipPlaceAnimation: skipNextPlaceAnimation,
                    badgeNamespace: aiBadgeNamespace,
                    onToggleDescription: togglePlaceDescription,
                    onUndoPlaceFix: undoAI
                )

                if mode == .reading, isShowingPlaceDescription, let description = placeState.description {
                    WritingPlaceDescriptionCard(
                        description: description,
                        onUndo: undoAI
                    )
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }

                switch mode {
                case .typing:
                    typingEditor
                case .reading:
                    readingStack(
                        memories: memories,
                        arrival: arrival,
                        aiBadge: aiBadge,
                        aiReminder: aiReminder,
                        versionsByMemoryID: supplementary.versionsByMemoryID
                    )
                }
            }
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { (proxy: GeometryProxy) -> CGFloat in
                proxy.size.height
            } action: { (height: CGFloat) in
                panelScrollContentHeight = height
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(
            height: WritingPanelMetrics.resolvedScrollHeight(
                measuredContentHeight: panelScrollContentHeight,
                maxContentHeight: maxScrollHeight
            ),
            alignment: .top
        )
        .frame(maxHeight: maxScrollHeight, alignment: .top)
        .phoneGlassPanel(solid: mode == .reading)
        .frame(maxHeight: maxPanelHeight, alignment: .bottom)
        .task(id: CommentsArrivalResolver.taskKey(photoID: currentID, arrival: arrival)) {
            await focusNotificationArrivalIfNeeded(arrival)
        }
        .animation(skipNextPlaceAnimation ? nil : (reduceMotion ? Motion.fadeIn : Motion.move), value: aiBadge)
        .animation(skipNextPlaceAnimation ? nil : Motion.fadeIn, value: placeState.displayedPlace)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(mode == .typing ? "writing.panel.typing" : "writing.panel.reading")
    }

    // MARK: Typing mode (B1, N4)

    private var showsDraftSaved: Bool {
        hasSavedDraftInSitting && !draftHasUnsavedEdits
    }

    private var draftBinding: Binding<String> {
        let targetID: String = ownWritingTargetID
        return Binding(
            get: { actions.memoryText(for: targetID) },
            set: { (newText: String) in
                guard newText != actions.memoryText(for: targetID) else { return }
                draftHasUnsavedEdits = true
                actions.updateDraft(newText, for: targetID)
            }
        )
    }

    private var typingEditor: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Write a memory…", text: draftBinding, axis: .vertical)
                .textFieldStyle(.plain)
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .tint(Paper.accent)
                .lineLimit(3...6)
                .focused($isEditorFocused)
                .accessibilityIdentifier("writing.editor")
                .task {
                    await Task.yield()
                    guard !Task.isCancelled, mode == .typing else { return }
                    isEditorFocused = true
                }

            if showsDraftSaved {
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                    Text("Draft saved")
                }
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("writing.draftSaved")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Paper.raised.opacity(colorScheme == .dark ? 0.65 : 0.85), in: shape)
        .overlay(shape.strokeBorder(Paper.ink.opacity(colorScheme == .dark ? 0.10 : 0.06), lineWidth: 0.5))
    }

    // MARK: Reading mode (B2, B3, C10)

    private func readingStack(
        memories: [WritingMemoryItem],
        arrival: CommentsNotificationArrival?,
        aiBadge: WritingAIStatusBadge,
        aiReminder: WritingAIReminderPresentation?,
        versionsByMemoryID: [String: WritingMemoryVersionHistory]
    ) -> some View {
        let hasOwn: Bool = memories.contains(where: \.isOwn)
        return VStack(alignment: .leading, spacing: 12) {
            if !memories.isEmpty {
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
                            arrival: arrival?.memoryID == item.memoryID ? arrival : nil,
                            history: versionsByMemoryID[item.memoryID]
                        )
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("writing.memory")
            }

            if !hasOwn {
                Button {
                    startEditing()
                } label: {
                    Text("Write a memory…")
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            Paper.well.opacity(colorScheme == .dark ? 0.55 : 0.70),
                            in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("writing.prompt")
            }

            if case .organizing = aiBadge {
                WritingAIOrganizingBadge(badgeNamespace: aiBadgeNamespace)
            }

            if let aiReminder {
                WritingAIReminderLine(reminder: aiReminder) {
                    router.showSettings()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func memoryRow(
        _ item: WritingMemoryItem,
        arrival: CommentsNotificationArrival?,
        history: WritingMemoryVersionHistory?
    ) -> some View {
        let identifier: String = item.isOpened
            ? "writing.memory.opened"
            : (item.isOwn ? "writing.memory.own" : "writing.memory.partner")
        let authorRow = ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                authorNameAndDot(item: item, arrival: arrival)
                earlierVersionsButton(item: item, history: history)
            }
            VStack(alignment: .leading, spacing: 2) {
                authorNameAndDot(item: item, arrival: arrival)
                earlierVersionsButton(item: item, history: history)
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
                } else {
                    Text(item.text)
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier(identifier)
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

            if !item.memoryID.isEmpty {
                MemoryCommentsBlock(
                    memoryID: item.memoryID,
                    highlight: arrival?.highlight ?? .none,
                    alwaysShowsComposer: arrival != nil,
                    defaultComposerTarget: arrival?.composerTarget,
                    activeTarget: $activeCommentTarget,
                    focusedTarget: $focusedCommentTarget
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        if arrival != nil {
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
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(AuthorNames.label(isOwn: item.isOwn, myName: myName, partnerName: partnerName))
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
            Button("Earlier versions") {
                presentingVersions = history
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(Paper.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .frame(minHeight: PhoneMetrics.control)
            .contentShape(Rectangle())
            .accessibilityIdentifier("writing.earlierVersions.\(item.isOwn ? "own" : "partner")")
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
        focusedCommentTarget = arrival.composerTarget
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, mode == .reading else { return }
        if activeCommentTarget == arrival.composerTarget, focusedCommentTarget == nil {
            focusedCommentTarget = arrival.composerTarget
        }
    }

    // MARK: Actions & lifecycle

    private func orderedMemories(for photo: TimelineItemSnapshot?) -> [WritingMemoryItem] {
        let writingTargetID: String = ownWritingTargetID
        let stored: [WritingMemoryInput] = (photo?.memories ?? []).map { (snippet: TimelineMemorySnippet) in
            WritingMemoryInput(memoryID: snippet.memoryID, text: snippet.text, isOwn: snippet.isOwn)
        }
        return WritingPageLayout.orderedMemories(
            from: stored,
            ownMemoryText: actions.memoryText(for: writingTargetID),
            unsentMemoryIDs: status.unsentMemoryIDs,
            openedMemoryID: activeMemoryID
        )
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

    private func configureIfNeeded(photo: TimelineItemSnapshot?) {
        let currentID: String = activePhotoID
        let writingTargetID: String = ownWritingTargetID
        guard configuredPhotoID != currentID, let photo else { return }
        configuredPhotoID = currentID
        lastFinishedCount = actions.memoryFinishedCount[writingTargetID] ?? 0
        let hasActiveDraft: Bool = actions.isWriting(photoID: writingTargetID) || actions.memoryDrafts[writingTargetID] != nil
        let hasOwnMemory: Bool = !actions.memoryText(for: writingTargetID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || photo.memories.contains { (snippet: TimelineMemorySnippet) in
                snippet.isOwn && !snippet.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        let initial: WritingPageMode = WritingPageLayout.initialMode(
            openedMemoryID: activeMemoryID,
            hasActiveDraft: hasActiveDraft,
            hasOwnMemory: hasOwnMemory
        )
        mode = initial
        if initial == .typing {
            isChromeHidden = false
            actions.beginWriting(for: writingTargetID)
            hasSavedDraftInSitting = (actions.draftSavedCount[writingTargetID] ?? 0) > 0
            draftHasUnsavedEdits = false
            isEditorFocused = true
        }
    }

    private func switchToPhoto(_ nextPhotoID: String) {
        let previousID: String = activePhotoID
        let nextCanonicalID: String = shelf.primaryPhotoID(for: nextPhotoID)
        guard nextCanonicalID != previousID else { return }
        let previousWritingTargetID: String = shelf.ownWritingTargetPhotoID(for: previousID)
        videoController.stop()
        livePhotoLoader.stop()
        actions.leaveWriting(for: previousWritingTargetID)
        isShowingPlaceDescription = false
        focusedCommentTarget = nil
        activeCommentTarget = nil
        zoomScale = 1.0
        liveMagnification = 1.0
        zoomOffset = .zero
        livePanOffset = .zero
        pagingDragOffsetX = 0
        currentPhotoID = nextCanonicalID
        configuredPhotoID = nil
        configureIfNeeded(photo: shelf.photo(id: nextCanonicalID))
    }

    private func startEditing() {
        let writingTargetID: String = ownWritingTargetID
        videoController.pause()
        focusedCommentTarget = nil
        isChromeHidden = false
        zoomScale = 1.0
        liveMagnification = 1.0
        zoomOffset = .zero
        livePanOffset = .zero
        actions.beginWriting(for: writingTargetID)
        hasSavedDraftInSitting = (actions.draftSavedCount[writingTargetID] ?? 0) > 0
        draftHasUnsavedEdits = false
        isShowingPlaceDescription = false
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            mode = .typing
        }
        isEditorFocused = true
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
        Task { @MainActor in
            await Task.yield()
            skipNextPlaceAnimation = false
        }
    }

    private func finishWriting() {
        let writingTargetID: String = ownWritingTargetID
        let saved: Bool = actions.finishWriting(for: writingTargetID)
        guard saved else { return }
        isEditorFocused = false
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            mode = .reading
        }
        let finishedNow: Int = actions.memoryFinishedCount[writingTargetID] ?? 0
        if finishedNow > lastFinishedCount {
            lastFinishedCount = finishedNow
            sentPlaneTrigger += 1
        }
    }

    private func toggleFavorite() {
        let currentID: String = activePhotoID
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

    // MARK: Fullscreen toggle, pinch-zoom, paging & pull-down dismiss (A-12, motion.md 6.1)

    private func handleBackdropSingleTap() {
        if mode == .typing {
            isEditorFocused = false
            return
        }
        let willHide: Bool = !isChromeHidden
        withAnimation(Motion.animation(willHide ? Motion.fadeOut : Motion.fadeIn, reduceMotion: reduceMotion)) {
            isChromeHidden = willHide
            if !willHide && PhoneMediaViewerGesturePolicy.isZoomed(zoomScale) {
                zoomScale = PhoneMediaViewerGesturePolicy.minimumZoomScale
                liveMagnification = 1.0
                zoomOffset = .zero
                livePanOffset = .zero
            }
        }
    }

    private var doubleTapZoomGesture: some Gesture {
        TapGesture(count: 2)
            .onEnded {
                guard mode == .reading else { return }
                let zoomingIn: Bool = !PhoneMediaViewerGesturePolicy.isZoomed(zoomScale)
                withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                    zoomScale = zoomingIn
                        ? PhoneMediaViewerGesturePolicy.doubleTapZoomScale
                        : PhoneMediaViewerGesturePolicy.minimumZoomScale
                    liveMagnification = 1.0
                    zoomOffset = .zero
                    livePanOffset = .zero
                    if zoomingIn {
                        isChromeHidden = true
                    }
                }
            }
    }

    private var pinchZoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { (value: MagnifyGesture.Value) in
                guard mode == .reading else { return }
                liveMagnification = value.magnification
                if PhoneMediaViewerGesturePolicy.isZoomed(zoomScale * value.magnification), !isChromeHidden {
                    withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) {
                        isChromeHidden = true
                    }
                }
            }
            .onEnded { (value: MagnifyGesture.Value) in
                guard mode == .reading else { return }
                let settled: CGFloat = PhoneMediaViewerGesturePolicy.settledScale(zoomScale * value.magnification)
                withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                    zoomScale = settled
                    liveMagnification = 1.0
                    if !PhoneMediaViewerGesturePolicy.isZoomed(settled) {
                        zoomOffset = .zero
                        livePanOffset = .zero
                    }
                }
            }
    }

    private func backdropDragGesture(containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { (value: DragGesture.Value) in
                if PhoneMediaViewerGesturePolicy.isZoomed(effectiveZoomScale) {
                    livePanOffset = value.translation
                    return
                }
                if activeDragAxis == nil {
                    let leadingDistance: CGFloat = layoutDirection == .rightToLeft
                        ? max(0, containerSize.width - value.startLocation.x)
                        : value.startLocation.x
                    let canPage: Bool = mode == .reading && chapterPhotoIDs.count > 1
                    activeDragAxis = PhoneMediaViewerGesturePolicy.lockDragAxis(
                        leadingEdgeDistance: leadingDistance,
                        translation: value.translation,
                        canPageHorizontally: canPage
                    )
                }
                switch activeDragAxis {
                case .verticalDismiss:
                    let down = CGFloat(PhotoDismissDrag.clampedTranslationY(Double(value.translation.height)))
                    dragTranslationY = down
                    crossedCloseThreshold = PhotoDismissDrag.crossedThreshold(for: Double(down))
                case .horizontalPage:
                    pagingDragOffsetX = value.translation.width * 0.45
                case .ignored, nil:
                    break
                }
            }
            .onEnded { (value: DragGesture.Value) in
                if PhoneMediaViewerGesturePolicy.isZoomed(effectiveZoomScale) {
                    let proposed = CGSize(
                        width: zoomOffset.width + value.translation.width,
                        height: zoomOffset.height + value.translation.height
                    )
                    let clamped = PhoneMediaViewerGesturePolicy.clampedPanOffset(
                        proposed: proposed,
                        containerSize: containerSize,
                        scale: effectiveZoomScale
                    )
                    withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                        zoomOffset = clamped
                        livePanOffset = .zero
                    }
                    return
                }

                let axis: PhoneMediaViewerGesturePolicy.DragAxis? = activeDragAxis
                activeDragAxis = nil
                crossedCloseThreshold = false

                switch axis {
                case .verticalDismiss:
                    let down = Double(PhotoDismissDrag.clampedTranslationY(Double(value.translation.height)))
                    let velocityY = Double(value.velocity.height)
                    if PhotoDismissDrag.shouldDismiss(translationY: down, velocityY: velocityY) {
                        videoController.stop()
                        livePhotoLoader.stop()
                        actions.leaveWriting(for: ownWritingTargetID)
                        dismiss()
                    } else {
                        withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                            dragTranslationY = 0
                        }
                    }
                case .horizontalPage:
                    let step: Int = PhoneMediaViewerGesturePolicy.pageStep(
                        translationX: value.translation.width,
                        velocityX: value.velocity.width,
                        containerWidth: containerSize.width,
                        isRightToLeft: layoutDirection == .rightToLeft
                    )
                    let ids: [String] = chapterPhotoIDs
                    if step != 0,
                       let index = ids.firstIndex(of: activePhotoID),
                       ids.indices.contains(index + step) {
                        let nextID: String = ids[index + step]
                        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
                            switchToPhoto(nextID)
                        }
                    } else {
                        withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                            pagingDragOffsetX = 0
                        }
                    }
                case .ignored, nil:
                    if dragTranslationY != 0 || pagingDragOffsetX != 0 {
                        withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                            dragTranslationY = 0
                            pagingDragOffsetX = 0
                        }
                    }
                }
            }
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
}

/// Pure panel height calculations for `WritingPage` so short memories hug their
/// content tightly while expanded place descriptions and Accessibility Dynamic
/// Type sizes stay safely below the top glass controls.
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
