import Foundation

/// Pure visibility, layout reservation, and scrubbing rules for the iPhone
/// full-screen photo viewer's bottom thumbnail filmstrip (`PhoneViewerFilmstripBar`).
///
/// All product-level display conditions and metrics live in `Configuration`
/// (with `Configuration.approved` capturing maple's 12-16 decisions: always
/// visible above the expanded memory card by 10 pt, 36 pt thumbnails in a
/// 40 pt bar, auto-hidden for single photos, typing/focused input, immersive
/// fullscreen, zoom, and modal sheets) so any behavior flip is a one-line PR.
public enum ViewerScrubberPolicy {
    /// Whether the filmstrip stays visible while browsing or hides after idle.
    public enum PresentationMode: Equatable, Sendable {
        /// Approved default (Q2 Option A): always visible in reading mode,
        /// fading out only in typing, immersive/zoomed, sheet, or single-photo states.
        case alwaysVisible
        /// Alternative (Q2 Option B): fades out after `idleTimeoutSeconds` of
        /// inactivity and reappears while paging or scrubbing.
        case autoHideWhenIdle(idleTimeoutSeconds: Double)
    }

    /// How the filmstrip coexists with the bottom memory card.
    public enum CoexistenceStyle: Equatable, Sendable {
        /// Approved default (Q1 Option A): sits above the expanded memory card.
        case aboveExpandedCard
        /// Alternative (Q1 Option B): sits above a collapsed single-line pill
        /// and hides while the user expands the full memory card.
        case aboveCollapsedPill
    }

    /// Centralized constants and display conditions for the viewer filmstrip.
    public struct Configuration: Equatable, Sendable {
        public var presentationMode: PresentationMode
        public var coexistenceStyle: CoexistenceStyle
        public var minimumPhotoCount: Int
        public var spacingAboveMemoryCard: Double
        public var metrics: PhotoFilmstripLayout.Metrics
        public var hidesWhenPlaceDescriptionExpanded: Bool
        public var hidesDuringVerticalDismissDrag: Bool
        public var enablesSelectionHaptics: Bool
        public var minimumHapticIntervalSeconds: Double

        public init(
            presentationMode: PresentationMode = .alwaysVisible,
            coexistenceStyle: CoexistenceStyle = .aboveExpandedCard,
            minimumPhotoCount: Int = 2,
            spacingAboveMemoryCard: Double = 10,
            metrics: PhotoFilmstripLayout.Metrics = .phone,
            hidesWhenPlaceDescriptionExpanded: Bool = true,
            hidesDuringVerticalDismissDrag: Bool = false,
            enablesSelectionHaptics: Bool = false,
            minimumHapticIntervalSeconds: Double = 0.045
        ) {
            self.presentationMode = presentationMode
            self.coexistenceStyle = coexistenceStyle
            self.minimumPhotoCount = max(minimumPhotoCount, 1)
            self.spacingAboveMemoryCard = spacingAboveMemoryCard.isFinite ? max(spacingAboveMemoryCard, 0) : 0
            self.metrics = metrics
            self.hidesWhenPlaceDescriptionExpanded = hidesWhenPlaceDescriptionExpanded
            self.hidesDuringVerticalDismissDrag = hidesDuringVerticalDismissDrag
            self.enablesSelectionHaptics = enablesSelectionHaptics
            self.minimumHapticIntervalSeconds = minimumHapticIntervalSeconds.isFinite
                ? max(minimumHapticIntervalSeconds, 0)
                : 0
        }

        /// Maple 12-16 approved defaults (Q1 Option A, Q2 Option A; haptics off
        /// per `docs/design/motion.md` 6.7).
        public static let approved = Configuration()
    }

    /// Individual reasons that suppress the filmstrip.
    public enum HideReason: Hashable, Sendable {
        case tooFewPhotos
        case panelHidden
        case typingMode
        case inputFocused
        case immersiveFullscreen
        case photoZoomed
        case dismissing
        case verticalDismissDrag
        case presentedSheet
        case placeDescriptionExpanded
        case expandedMemoryCard
        case idleAutoHidden
    }

    /// Snapshot of `WritingPage` state used to resolve filmstrip visibility.
    public struct VisibilityInput: Equatable, Sendable {
        public var photoCount: Int
        public var mode: WritingPageMode
        public var isInputFocused: Bool
        public var isChromeHidden: Bool
        public var isPhotoZoomed: Bool
        public var isDraggingToDismiss: Bool
        public var isDismissing: Bool
        public var hasPresentedSheet: Bool
        public var isPanelShown: Bool
        public var isShowingPlaceDescription: Bool
        public var isMemoryCardExpanded: Bool
        public var isScrubbing: Bool
        public var isPaging: Bool
        public var secondsSinceLastInteraction: Double

        public init(
            photoCount: Int,
            mode: WritingPageMode = .reading,
            isInputFocused: Bool = false,
            isChromeHidden: Bool = false,
            isPhotoZoomed: Bool = false,
            isDraggingToDismiss: Bool = false,
            isDismissing: Bool = false,
            hasPresentedSheet: Bool = false,
            isPanelShown: Bool = true,
            isShowingPlaceDescription: Bool = false,
            isMemoryCardExpanded: Bool = false,
            isScrubbing: Bool = false,
            isPaging: Bool = false,
            secondsSinceLastInteraction: Double = 0
        ) {
            self.photoCount = max(photoCount, 0)
            self.mode = mode
            self.isInputFocused = isInputFocused
            self.isChromeHidden = isChromeHidden
            self.isPhotoZoomed = isPhotoZoomed
            self.isDraggingToDismiss = isDraggingToDismiss
            self.isDismissing = isDismissing
            self.hasPresentedSheet = hasPresentedSheet
            self.isPanelShown = isPanelShown
            self.isShowingPlaceDescription = isShowingPlaceDescription
            self.isMemoryCardExpanded = isMemoryCardExpanded
            self.isScrubbing = isScrubbing
            self.isPaging = isPaging
            self.secondsSinceLastInteraction = secondsSinceLastInteraction.isFinite
                ? max(secondsSinceLastInteraction, 0)
                : 0
        }
    }

    /// Resolved visibility and vertical height reservation for `WritingPage`.
    public struct VisibilityDecision: Equatable, Sendable {
        public let isVisible: Bool
        public let hiddenReasons: Set<HideReason>
        public let reservedBottomHeight: Double
        public let allowsInteraction: Bool

        public init(
            isVisible: Bool,
            hiddenReasons: Set<HideReason>,
            reservedBottomHeight: Double,
            allowsInteraction: Bool
        ) {
            self.isVisible = isVisible
            self.hiddenReasons = hiddenReasons
            self.reservedBottomHeight = reservedBottomHeight
            self.allowsInteraction = allowsInteraction
        }
    }

    /// Evaluates whether the filmstrip should be visible and how much vertical
    /// clearance it reserves above the memory card.
    public static func evaluate(
        _ input: VisibilityInput,
        configuration: Configuration = .approved
    ) -> VisibilityDecision {
        var reasons: Set<HideReason> = []

        if input.photoCount < configuration.minimumPhotoCount {
            reasons.insert(.tooFewPhotos)
        }
        if !input.isPanelShown {
            reasons.insert(.panelHidden)
        }
        if input.mode == .typing {
            reasons.insert(.typingMode)
        }
        if input.isInputFocused {
            reasons.insert(.inputFocused)
        }
        if input.isChromeHidden {
            reasons.insert(.immersiveFullscreen)
        }
        if input.isPhotoZoomed {
            reasons.insert(.photoZoomed)
        }
        if input.isDismissing {
            reasons.insert(.dismissing)
        }
        if configuration.hidesDuringVerticalDismissDrag && input.isDraggingToDismiss {
            reasons.insert(.verticalDismissDrag)
        }
        if input.hasPresentedSheet {
            reasons.insert(.presentedSheet)
        }
        if configuration.hidesWhenPlaceDescriptionExpanded && input.isShowingPlaceDescription {
            reasons.insert(.placeDescriptionExpanded)
        }
        if configuration.coexistenceStyle == .aboveCollapsedPill && input.isMemoryCardExpanded {
            reasons.insert(.expandedMemoryCard)
        }
        if case .autoHideWhenIdle(let timeout) = configuration.presentationMode {
            let effectiveTimeout: Double = timeout.isFinite ? max(timeout, 0) : 0
            if !input.isScrubbing && !input.isPaging && input.secondsSinceLastInteraction >= effectiveTimeout {
                reasons.insert(.idleAutoHidden)
            }
        }

        let visible: Bool = reasons.isEmpty
        return VisibilityDecision(
            isVisible: visible,
            hiddenReasons: reasons,
            reservedBottomHeight: reservedBottomHeight(isVisible: visible, configuration: configuration),
            allowsInteraction: visible && !input.isDismissing && !input.isDraggingToDismiss
        )
    }

    /// Vertical space reserved by the filmstrip plus its gap above the memory card.
    public static func reservedBottomHeight(
        isVisible: Bool,
        configuration: Configuration = .approved
    ) -> Double {
        guard isVisible else { return 0 }
        let bar: Double = configuration.metrics.barHeight.isFinite ? max(configuration.metrics.barHeight, 0) : 0
        return bar + configuration.spacingAboveMemoryCard
    }

    /// Combines the measured memory card height with the filmstrip reservation
    /// so `WritingComposerMetrics.readingPhotoVerticalOffset` centers the photo
    /// cleanly above both overlays.
    public static func effectiveBottomOverlayHeight(
        memoryCardHeight: Double,
        isScrubberVisible: Bool,
        configuration: Configuration = .approved
    ) -> Double {
        let base: Double = memoryCardHeight.isFinite ? max(memoryCardHeight, 0) : 0
        return base + reservedBottomHeight(isVisible: isScrubberVisible, configuration: configuration)
    }

    /// Prevents pager-driven recentering from fighting the user's finger while
    /// an active scrub gesture is driving photo selection.
    public static func shouldFollowExternalPhotoChange(isScrubbing: Bool) -> Bool {
        !isScrubbing
    }

    /// Resolves the next index for VoiceOver adjustable actions (increment /
    /// decrement), returning `nil` when out of bounds or already at an endpoint.
    public static func steppedIndex(from currentIndex: Int, delta: Int, count: Int) -> Int? {
        guard count > 0, delta != 0, currentIndex >= 0, currentIndex < count else {
            return nil
        }
        let sum = currentIndex.addingReportingOverflow(delta)
        let target: Int = sum.overflow ? (delta > 0 ? count - 1 : 0) : min(max(sum.partialValue, 0), count - 1)
        return target == currentIndex ? nil : target
    }

    /// Deduplicates rapid hit-tests and gates selection haptics from
    /// `Configuration` (off by default per `docs/design/motion.md` 6.7) during
    /// a continuous finger scrub across the filmstrip.
    public struct ScrubSession: Equatable, Sendable {
        public struct StepOutcome: Equatable, Sendable {
            public let index: Int
            public let photoID: String
            public let shouldEmitSelection: Bool
            public let shouldPlaySelectionHaptic: Bool

            public init(
                index: Int,
                photoID: String,
                shouldEmitSelection: Bool,
                shouldPlaySelectionHaptic: Bool
            ) {
                self.index = index
                self.photoID = photoID
                self.shouldEmitSelection = shouldEmitSelection
                self.shouldPlaySelectionHaptic = shouldPlaySelectionHaptic
            }
        }

        public let enablesSelectionHaptics: Bool
        public let minimumHapticInterval: Double
        public private(set) var lastEmittedPhotoID: String?
        public private(set) var lastHapticTimestamp: Double?

        public init(
            initialPhotoID: String? = nil,
            configuration: Configuration = .approved
        ) {
            self.lastEmittedPhotoID = initialPhotoID
            self.lastHapticTimestamp = nil
            self.enablesSelectionHaptics = configuration.enablesSelectionHaptics
            self.minimumHapticInterval = configuration.minimumHapticIntervalSeconds
        }

        /// Processes a hit at `rawIndex` inside `orderedPhotoIDs` at monotonic
        /// `timestamp` (seconds). Returns `nil` when the list is empty.
        public mutating func step(
            toIndex rawIndex: Int,
            in orderedPhotoIDs: [String],
            timestamp: Double
        ) -> StepOutcome? {
            guard !orderedPhotoIDs.isEmpty else { return nil }
            let clampedIndex: Int = min(max(rawIndex, 0), orderedPhotoIDs.count - 1)
            let photoID: String = orderedPhotoIDs[clampedIndex]
            guard photoID != lastEmittedPhotoID else {
                return StepOutcome(
                    index: clampedIndex,
                    photoID: photoID,
                    shouldEmitSelection: false,
                    shouldPlaySelectionHaptic: false
                )
            }
            lastEmittedPhotoID = photoID
            let playHaptic: Bool
            if enablesSelectionHaptics, timestamp.isFinite {
                if let lastHaptic = lastHapticTimestamp {
                    playHaptic = (timestamp - lastHaptic) >= minimumHapticInterval
                } else {
                    playHaptic = true
                }
                if playHaptic {
                    lastHapticTimestamp = timestamp
                }
            } else {
                playHaptic = false
            }
            return StepOutcome(
                index: clampedIndex,
                photoID: photoID,
                shouldEmitSelection: true,
                shouldPlaySelectionHaptic: playHaptic
            )
        }

        public mutating func reset(currentPhotoID: String? = nil) {
            lastEmittedPhotoID = currentPhotoID
            lastHapticTimestamp = nil
        }
    }
}
