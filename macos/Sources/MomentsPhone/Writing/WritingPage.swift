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
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""

    @Namespace private var aiBadgeNamespace

    @State private var mode: WritingPageMode = .reading
    @State private var didConfigureInitialMode = false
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
    @State private var dismissDragAxis: PhoneInteractivePopPolicy.DismissDragAxis?
    @State private var crossedCloseThreshold = false
    @State private var favoritePulse = false
    @State private var panelScrollContentHeight: CGFloat = 0

    @FocusState private var isEditorFocused: Bool
    @FocusState private var focusedCommentTarget: CommentsComposerTarget?

    var body: some View {
        let _ = shelf.cards
        let photo: TimelineItemSnapshot? = shelf.photo(id: photoID)
        let memories: [WritingMemoryItem] = orderedMemories(for: photo)
        let isFavorite: Bool = actions.isFavorite(photoID: photoID)
        let dragScale: CGFloat = reduceMotion ? 1 : CGFloat(PhotoDismissDrag.scale(for: Double(dragTranslationY)))
        let dragOpacity: Double = PhotoDismissDrag.backdropOpacity(for: Double(dragTranslationY))

        ZStack {
            // Full-screen photo backdrop and sent paper plane: ignore safe area
            // and keyboard so the photo never shifts or reloads when typing.
            GeometryReader { (proxy: GeometryProxy) in
                ZStack {
                    Paper.canvas
                        .opacity(1 - dragOpacity)

                    if photo != nil {
                        WritingPhotoBackdrop(
                            photoID: photoID,
                            screenSize: proxy.size,
                            onBrightnessChange: { (brightness: Double?) in
                                photoBrightness = brightness
                            }
                        )
                        .scaleEffect(dragScale)
                        .offset(y: dragTranslationY)
                        .gesture(dismissDragGesture(containerWidth: proxy.size.width))
                        .onTapGesture {
                            if mode == .typing {
                                isEditorFocused = false
                            }
                        }

                        PhonePaperPlaneSent(trigger: sentPlaneTrigger, brightness: photoBrightness)
                    } else if !shelf.isBuilt {
                        Paper.canvas
                        WaitingIndicator()
                    } else {
                        Paper.canvas
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .ignoresSafeArea()

            // Foreground glass chrome: respects safe area and floats the typing
            // panel cleanly above the system keyboard.
            GeometryReader { (proxy: GeometryProxy) in
                VStack(spacing: 0) {
                    topBar(isFavorite: isFavorite, hasPhoto: photo != nil)
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.top, 8)

                    if photo == nil && shelf.isBuilt {
                        unavailablePhotoState
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Spacer(minLength: 0)
                    }

                    if let photo {
                        bottomPanel(
                            photo: photo,
                            memories: memories,
                            containerHeight: proxy.size.height
                        )
                        .padding(.horizontal, PhoneMetrics.screenInset)
                        .padding(.bottom, 10)
                        .offset(y: panelShown || reduceMotion ? 0 : 48)
                        .opacity(panelShown ? 1 : 0)
                        .opacity(dragTranslationY > 0 ? max(0, 1 - Double(dragTranslationY) / PhotoDismissDrag.dismissDistance) : 1)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .phoneInteractivePopEnabled()
        .tint(Paper.accent)
        .phoneFeedback(.memorySent, trigger: sentPlaneTrigger)
        .phoneFeedback(.closeThreshold, crossed: crossedCloseThreshold)
        .onAppear {
            configureIfNeeded(photo: shelf.photo(id: photoID))
        }
        .onChange(of: shelf.photo(id: photoID)?.id) {
            configureIfNeeded(photo: shelf.photo(id: photoID))
        }
        .onDisappear {
            actions.leaveWriting(for: photoID)
        }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase != .active {
                actions.saveDraft(for: photoID)
            }
        }
        .onChange(of: actions.draftSavedCount[photoID] ?? 0) { (old: Int, new: Int) in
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

    // MARK: Top glass controls

    private func topBar(isFavorite: Bool, hasPhoto: Bool) -> some View {
        let showBackImmediately: Bool = !hasPhoto && shelf.isBuilt
        return HStack(spacing: 12) {
            PhoneGlassButton("Back", symbol: "chevron.backward", glass: hasPhoto ? .onPhoto : .regular, iconOnly: true) {
                actions.leaveWriting(for: photoID)
                dismiss()
            }
            .accessibilityIdentifier("writing.back")
            .scaleEffect(backShown || showBackImmediately || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
            .opacity(backShown || showBackImmediately ? 1 : 0)

            Spacer(minLength: 0)

            if hasPhoto {
                trailingControl(isFavorite: isFavorite)
                    .scaleEffect(trailingShown || reduceMotion ? 1 : MotionTiming.minimumEntryScale)
                    .opacity(trailingShown ? 1 : 0)
            }
        }
    }

    private var unavailablePhotoState: some View {
        let recoverableDraft: String = actions.memoryText(for: photoID).trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            VStack(spacing: 16) {
                PaperEmptyState(
                    symbol: "photo",
                    title: String(localized: "The photo could not be loaded.")
                ) {
                    PhoneActionButton("Back", kind: .plain, size: .small) {
                        actions.leaveWriting(for: photoID)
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
                glass: .onPhoto,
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
        let supplementary: WritingSupplementaryData = writingSupplementary(photoID)
        let fix: PhotoNoteService.PlaceFix? = actions.placeFix(for: photoID)
        let placeState: WritingPlaceBannerState = WritingAIStateLayout.placeState(
            photoID: photoID,
            basePlace: photo.placeHint,
            placeFixNoteID: fix?.noteID,
            placeFixWrittenName: fix?.writtenName,
            correctedFromOverride: supplementary.correctedFrom,
            description: supplementary.placeDescription
        )
        let aiBadge: WritingAIStatusBadge = WritingAIStateLayout.statusBadge(
            aiEnabled: aiEnabled,
            isOrganizing: actions.isOrganizingMemory(for: photoID),
            placeState: placeState
        )
        let aiReminder: WritingAIReminderPresentation? = WritingAIStateLayout.reminder(
            aiEnabled: aiEnabled,
            failure: actions.organizeReminder(for: photoID)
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
                openedMemoryID: memoryID,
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
        .task(id: CommentsArrivalResolver.taskKey(photoID: photoID, arrival: arrival)) {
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
        Binding(
            get: { actions.memoryText(for: photoID) },
            set: { (newText: String) in
                guard newText != actions.memoryText(for: photoID) else { return }
                draftHasUnsavedEdits = true
                actions.updateDraft(newText, for: photoID)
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
        let key: String = CommentsArrivalResolver.taskKey(photoID: photoID, arrival: arrival)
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
        let stored: [WritingMemoryInput] = (photo?.memories ?? []).map { (snippet: TimelineMemorySnippet) in
            WritingMemoryInput(memoryID: snippet.memoryID, text: snippet.text, isOwn: snippet.isOwn)
        }
        return WritingPageLayout.orderedMemories(
            from: stored,
            ownMemoryText: actions.memoryText(for: photoID),
            unsentMemoryIDs: status.unsentMemoryIDs,
            openedMemoryID: memoryID
        )
    }

    private func configureIfNeeded(photo: TimelineItemSnapshot?) {
        guard !didConfigureInitialMode, let photo else { return }
        didConfigureInitialMode = true
        lastFinishedCount = actions.memoryFinishedCount[photoID] ?? 0
        let hasActiveDraft: Bool = actions.isWriting(photoID: photoID) || actions.memoryDrafts[photoID] != nil
        let hasOwnMemory: Bool = !actions.memoryText(for: photoID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || photo.memories.contains { (snippet: TimelineMemorySnippet) in
                snippet.isOwn && !snippet.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        let initial: WritingPageMode = WritingPageLayout.initialMode(
            openedMemoryID: memoryID,
            hasActiveDraft: hasActiveDraft,
            hasOwnMemory: hasOwnMemory
        )
        mode = initial
        if initial == .typing {
            actions.beginWriting(for: photoID)
            hasSavedDraftInSitting = (actions.draftSavedCount[photoID] ?? 0) > 0
            draftHasUnsavedEdits = false
            isEditorFocused = true
        }
    }

    private func startEditing() {
        focusedCommentTarget = nil
        actions.beginWriting(for: photoID)
        hasSavedDraftInSitting = (actions.draftSavedCount[photoID] ?? 0) > 0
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
        let saved: Bool = actions.finishWriting(for: photoID)
        guard saved else { return }
        isEditorFocused = false
        withAnimation(Motion.animation(Motion.move, reduceMotion: reduceMotion)) {
            mode = .reading
        }
        let finishedNow: Int = actions.memoryFinishedCount[photoID] ?? 0
        if finishedNow > lastFinishedCount {
            lastFinishedCount = finishedNow
            sentPlaneTrigger += 1
        }
    }

    private func toggleFavorite() {
        guard actions.toggleFavorite(for: photoID) != nil else { return }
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

    // MARK: Pull-down dismiss & entrance motion (motion.md 6.1)

    private func dismissDragGesture(containerWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { (value: DragGesture.Value) in
                if dismissDragAxis == nil {
                    let leadingDistance: CGFloat = layoutDirection == .rightToLeft
                        ? max(0, containerWidth - value.startLocation.x)
                        : value.startLocation.x
                    dismissDragAxis = PhoneInteractivePopPolicy.lockPhotoDismissDrag(
                        leadingEdgeDistance: leadingDistance,
                        translation: value.translation
                    )
                }
                guard dismissDragAxis == .verticalDismiss else { return }
                let down = CGFloat(PhotoDismissDrag.clampedTranslationY(Double(value.translation.height)))
                dragTranslationY = down
                crossedCloseThreshold = PhotoDismissDrag.crossedThreshold(for: Double(down))
            }
            .onEnded { (value: DragGesture.Value) in
                let activeAxis: PhoneInteractivePopPolicy.DismissDragAxis? = dismissDragAxis
                dismissDragAxis = nil
                crossedCloseThreshold = false
                guard activeAxis == .verticalDismiss else {
                    if dragTranslationY != 0 {
                        withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                            dragTranslationY = 0
                        }
                    }
                    return
                }
                let down = Double(PhotoDismissDrag.clampedTranslationY(Double(value.translation.height)))
                let velocityY = Double(value.velocity.height)
                if PhotoDismissDrag.shouldDismiss(translationY: down, velocityY: velocityY) {
                    actions.leaveWriting(for: photoID)
                    dismiss()
                } else {
                    withAnimation(Motion.animation(Motion.toss, reduceMotion: reduceMotion)) {
                        dragTranslationY = 0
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
