import Foundation

/// Whether the iPhone photo page is showing the typing editor (mock-up B1)
/// or the settled memories panel (mock-up B2).
public enum WritingPageMode: Equatable, Sendable {
    case typing
    case reading
}

/// One memory entry handed to `WritingPage` after ordering (partner above,
/// own below) and filtering out blank entries.
public struct WritingMemoryItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let memoryID: String
    public let text: String
    public let isOwn: Bool
    public let isUnsent: Bool
    public let isOpened: Bool
    public let isMasked: Bool

    public init(
        id: String,
        memoryID: String,
        text: String,
        isOwn: Bool,
        isUnsent: Bool,
        isOpened: Bool,
        isMasked: Bool = false
    ) {
        self.id = id
        self.memoryID = memoryID
        self.text = text
        self.isOwn = isOwn
        self.isUnsent = isUnsent
        self.isOpened = isOpened
        self.isMasked = isMasked
    }
}

/// A lightweight input describing a stored memory before `WritingPageLayout`
/// orders and filters it.
public struct WritingMemoryInput: Equatable, Sendable {
    public let memoryID: String
    public let text: String
    public let isOwn: Bool
    public let isMasked: Bool

    public init(memoryID: String, text: String, isOwn: Bool, isMasked: Bool = false) {
        self.memoryID = memoryID
        self.text = text
        self.isOwn = isOwn
        self.isMasked = isMasked
    }
}

/// Pure presentation rules for the iPhone writing page: which mode it opens
/// in, how both people's memories are ordered, when the sharp photo may fade
/// in, and how a photo's luminance is averaged for the sent paper plane.
public enum WritingPageLayout {
    /// Synthetic identifier used briefly when this person has just written a
    /// new memory and the shelf has not rebuilt its snapshot yet.
    public static let pendingOwnMemoryID = "local-own-memory"

    /// Decides whether opening a photo starts ready to type (B1) or in the
    /// clean reading/browsing state (B2, Product #3 / S4-1).
    ///
    /// - Opening from a notification about a specific memory always lands in
    ///   reading mode so the referenced memory is shown immediately.
    /// - Returning to a photo with an in-progress draft resumes typing.
    /// - Opening from an explicit write entry point (`opensForWriting == true`,
    ///   such as Recent's "Not written yet" strip) enters typing mode directly,
    ///   on a written photo only when words of a daily send wait to be given
    ///   back (`hasUnsentWords`, such as after Undo Send).
    /// - Otherwise (browsing from Moments, Chapters, Recent day photos, or a
    ///   photo link) opens in clean reading mode with Favorite in the top bar
    ///   and the "Write a memory…" prompt at the bottom.
    public static func initialMode(
        openedMemoryID: String?,
        hasActiveDraft: Bool,
        hasOwnMemory: Bool,
        opensForWriting: Bool = false,
        hasUnsentWords: Bool = false
    ) -> WritingPageMode {
        if let openedMemoryID, !openedMemoryID.isEmpty {
            return .reading
        }
        if hasActiveDraft {
            return .typing
        }
        if opensForWriting && (!hasOwnMemory || hasUnsentWords) {
            return .typing
        }
        return .reading
    }

    /// Only explicit write entry points raise the keyboard immediately on open;
    /// browsing and resuming an existing draft keep the keyboard down until
    /// tapped so opening transitions stay smooth.
    public static func shouldAutoFocusOnOpen(
        initialMode: WritingPageMode,
        opensForWriting: Bool
    ) -> Bool {
        initialMode == .typing && opensForWriting
    }

    /// Resolves whether configuring a photo should honor an explicit write
    /// route (`opensForWriting: true`): only once for the initially opened
    /// photo, never again after paging away and returning.
    public static func effectiveOpensForWriting(
        routeOpensForWriting: Bool,
        isInitialPhoto: Bool,
        hasConsumedInitialWriteEntry: Bool
    ) -> Bool {
        routeOpensForWriting && isInitialPhoto && !hasConsumedInitialWriteEntry
    }

    /// Orders memories for the reading panel: the partner's above, this
    /// person's below (matching the Mac and mock-up B2), dropping blank items.
    ///
    /// `ownMemoryText` comes straight from `PhoneActions.memoryText(for:)` so
    /// newly saved words appear immediately before `ChapterShelf` finishes its
    /// background refresh.
    public static func orderedMemories(
        from stored: [WritingMemoryInput],
        ownMemoryText: String?,
        unsentMemoryIDs: Set<String>,
        openedMemoryID: String?
    ) -> [WritingMemoryItem] {
        var result: [WritingMemoryItem] = []

        for entry in stored where !entry.isOwn {
            guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            result.append(WritingMemoryItem(
                id: entry.memoryID.isEmpty ? "partner-\(result.count)" : entry.memoryID,
                memoryID: entry.memoryID,
                text: entry.text,
                isOwn: false,
                isUnsent: unsentMemoryIDs.contains(entry.memoryID),
                isOpened: !entry.isMasked && openedMemoryID != nil && entry.memoryID == openedMemoryID,
                isMasked: entry.isMasked
            ))
        }

        let storedOwn: WritingMemoryInput? = stored.last(where: \.isOwn)
        let resolvedOwnText: String = ownMemoryText ?? storedOwn?.text ?? ""
        if !resolvedOwnText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ownID: String = storedOwn?.memoryID ?? pendingOwnMemoryID
            result.append(WritingMemoryItem(
                id: ownID.isEmpty ? pendingOwnMemoryID : ownID,
                memoryID: ownID,
                text: resolvedOwnText,
                isOwn: true,
                isUnsent: unsentMemoryIDs.contains(ownID),
                isOpened: openedMemoryID != nil && ownID == openedMemoryID
            ))
        }

        return result
    }

    /// Seconds to wait before the higher-resolution photo fades in over the
    /// already-cached thumbnail (motion spec 6.1: never before 0.18 s).
    public static let sharpRevealEarliest: Double = 0.18

    public static func sharpRevealDelay(elapsed: Double) -> Double {
        ViewerZoomPath.sharpRevealDelay(elapsed: elapsed, landsAt: sharpRevealEarliest, earliest: sharpRevealEarliest)
    }

    /// Mean Rec. 709 luminance in `0...1` for tightly packed 8-bit RGBA
    /// pixels (`4` bytes per pixel). Returns `nil` when there are no whole
    /// pixels, which `PaperPlaneIntro.drawsLight` treats as bright.
    public static func meanLuminance(rgbaBytes: [UInt8]) -> Double? {
        let pixelCount: Int = rgbaBytes.count / 4
        guard pixelCount > 0 else { return nil }
        var sum = 0.0
        for index in 0..<pixelCount {
            let base: Int = index * 4
            let red = Double(rgbaBytes[base])
            let green = Double(rgbaBytes[base + 1])
            let blue = Double(rgbaBytes[base + 2])
            sum += (0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255.0
        }
        return min(1.0, max(0.0, sum / Double(pixelCount)))
    }
}

/// Pull-down-to-dismiss geometry for the full-screen photo (motion spec 6.1):
/// tracks 1:1 with the finger, shrinks linearly to 0.7 over 340 points, taps
/// once when crossing 110 points, and dismisses when released past 110 points
/// or faster than 650 points/second downward.
public enum PhotoDismissDrag {
    /// Downward distance over which the photo shrinks to `minimumScale`.
    public static let fullScaleDistance: Double = 340
    /// Smallest scale reached while dragging downward.
    public static let minimumScale: Double = 0.7
    /// Downward distance that crosses the close threshold (triggers a light tap).
    public static let dismissDistance: Double = 110
    /// Downward velocity (points/second) that dismisses even short drags.
    public static let dismissVelocity: Double = 650

    /// Only downward translation moves the photo; upward drags stay at 0.
    public static func clampedTranslationY(_ translationY: Double) -> Double {
        guard translationY.isFinite else { return 0 }
        return max(0, translationY)
    }

    /// Photo scale while dragging downward: 1 at rest, linearly down to 0.7 at
    /// 340 points, clamped there.
    public static func scale(for translationY: Double) -> Double {
        let progress: Double = min(1, clampedTranslationY(translationY) / fullScaleDistance)
        return 1.0 - (1.0 - minimumScale) * progress
    }

    /// Whether the finger has crossed the close threshold (110 points).
    public static func crossedThreshold(for translationY: Double) -> Bool {
        clampedTranslationY(translationY) >= dismissDistance
    }

    /// Whether letting go at `translationY` with downward `velocityY` closes
    /// the photo page.
    public static func shouldDismiss(translationY: Double, velocityY: Double) -> Bool {
        let down: Double = clampedTranslationY(translationY)
        guard down > 0 else { return false }
        if down >= dismissDistance { return true }
        return velocityY.isFinite && velocityY >= dismissVelocity
    }

    /// Backdrop opacity factor (1 at rest, easing down to 0.5 at full drag) so
    /// the view behind begins to show as the photo shrinks.
    public static func backdropOpacity(for translationY: Double) -> Double {
        let progress: Double = min(1, clampedTranslationY(translationY) / fullScaleDistance)
        return 1.0 - 0.5 * progress
    }
}

/// Pure geometry helpers for the iPhone system `.zoom` photo transition
/// (Apple Photos parity item #1): computes the destination alignment rect that
/// smoothly expands a 1:1 square grid tile into the photo's natural aspect
/// ratio, and decides whether the Moments grid must scroll synchronously to
/// bring the paged-to photo N into the unobstructed viewport before closing.
public enum PhotoZoomTransitionGeometry {
    public struct Rect: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    /// Centered aspect-fit frame of a photo inside the full-screen viewport.
    /// Returns `nil` when viewport dimensions are non-positive or non-finite.
    public static func alignmentRect(
        viewportWidth: Double,
        viewportHeight: Double,
        aspectRatio: Double?,
        fallbackAspectRatio: Double = WritingComposerMetrics.fallbackAspectRatio
    ) -> Rect? {
        guard viewportWidth.isFinite, viewportHeight.isFinite,
              viewportWidth > 0, viewportHeight > 0 else {
            return nil
        }
        let resolvedRatio: Double
        if let aspectRatio, aspectRatio.isFinite, aspectRatio > 0 {
            resolvedRatio = aspectRatio
        } else if fallbackAspectRatio.isFinite, fallbackAspectRatio > 0 {
            resolvedRatio = fallbackAspectRatio
        } else {
            resolvedRatio = 1.0
        }
        let viewportAspect: Double = viewportWidth / viewportHeight
        let fittedWidth: Double
        let fittedHeight: Double
        if resolvedRatio >= viewportAspect {
            fittedWidth = viewportWidth
            fittedHeight = viewportWidth / resolvedRatio
        } else {
            fittedHeight = viewportHeight
            fittedWidth = viewportHeight * resolvedRatio
        }
        return Rect(
            x: (viewportWidth - fittedWidth) * 0.5,
            y: (viewportHeight - fittedHeight) * 0.5,
            width: fittedWidth,
            height: fittedHeight
        )
    }

    /// Whether the Moments grid should scroll synchronously before closing back
    /// to a photo's tile.
    ///
    /// - When returning to the exact tile that opened the viewer
    ///   (`isPagedAwayFromInitial == false`), leaves the scroll position alone
    ///   whenever at least half the tile is visible (`ViewerZoomPath.minimumVisibleShare`)
    ///   so opening and immediately closing never shifts the grid.
    /// - When the user paged to another photo N (`isPagedAwayFromInitial == true`),
    ///   scrolls whenever tile N is not almost completely inside the unobstructed
    ///   viewport (`>= 0.95` visible), ensuring the return flight lands on a clear
    ///   tile rather than underneath the top navigation bar or bottom tab bar.
    public static func shouldScrollSourceCellIntoView(
        cellMinY: Double,
        cellMaxY: Double,
        visibleMinY: Double,
        visibleMaxY: Double,
        isPagedAwayFromInitial: Bool
    ) -> Bool {
        guard cellMinY.isFinite, cellMaxY.isFinite,
              visibleMinY.isFinite, visibleMaxY.isFinite else {
            return false
        }
        let cellHeight: Double = cellMaxY - cellMinY
        guard cellHeight > 0, visibleMaxY > visibleMinY else { return false }
        let overlap: Double = max(0, min(cellMaxY, visibleMaxY) - max(cellMinY, visibleMinY))
        let visibleShare: Double = overlap / cellHeight
        let requiredShare: Double = isPagedAwayFromInitial ? 0.95 : ViewerZoomPath.minimumVisibleShare
        return visibleShare < requiredShare
    }

    /// Clamped vertical `contentOffset.y` that places `cellMidY` at the vertical
    /// center of the unobstructed viewport (`[insetTop, viewportHeight - insetBottom]`).
    public static func centeredScrollOffsetY(
        cellMidY: Double,
        viewportHeight: Double,
        insetTop: Double,
        insetBottom: Double,
        contentHeight: Double
    ) -> Double {
        guard cellMidY.isFinite, viewportHeight.isFinite,
              insetTop.isFinite, insetBottom.isFinite, contentHeight.isFinite else {
            return 0
        }
        let usableHeight: Double = max(0, viewportHeight - insetTop - insetBottom)
        let desiredViewportY: Double = insetTop + usableHeight * 0.5
        let proposed: Double = cellMidY - desiredViewportY
        let minOffset: Double = -insetTop
        let maxOffset: Double = max(minOffset, contentHeight + insetBottom - viewportHeight)
        return min(max(proposed, minOffset), maxOffset)
    }

    /// Linearly fades the warm paper (or immersive black) canvas from `1.0` to
    /// `0.0` over `fadeDistance` points of pull-down displacement so the
    /// stationary Moments grid and blank source cell emerge 1:1 with the finger.
    public static func interactiveBackdropOpacity(
        forDragDistance distance: Double,
        fadeDistance: Double = 180.0
    ) -> Double {
        guard distance.isFinite, fadeDistance.isFinite, fadeDistance > 0 else { return 1.0 }
        let clamped: Double = max(0, distance)
        return max(0.0, min(1.0, 1.0 - clamped / fadeDistance))
    }
}

/// Pure gesture gating rules for `UIViewController.Transition.ZoomOptions.interactiveDismissShouldBegin`
/// so system zoom dismissal cooperates cleanly with zoomed panning, below-fit
/// pinch rubber-banding, horizontal paging, leading-edge swipe-back, the typing
/// composer keyboard, and modal sheets.
public enum PhotoZoomDismissPolicy {
    /// Minimum ratio `|vy| / |vx|` for a downward (including diagonal) pull to
    /// initiate interactive zoom dismissal instead of horizontal paging.
    public static let downwardAxisRatio: Double = 0.75

    public static func shouldBegin(
        willBegin: Bool,
        isZoomed: Bool,
        isPinching: Bool,
        isEditorFocused: Bool,
        hasPresentedSheet: Bool,
        locationX: Double,
        viewportWidth: Double,
        velocityX: Double,
        velocityY: Double,
        isRightToLeft: Bool,
        hasMultiplePages: Bool,
        leadingEdgeBand: Double = 36
    ) -> Bool {
        guard willBegin,
              !isZoomed,
              !isPinching,
              !isEditorFocused,
              !hasPresentedSheet,
              locationX.isFinite,
              viewportWidth.isFinite,
              velocityX.isFinite,
              velocityY.isFinite else {
            return false
        }

        let absX: Double = abs(velocityX)
        let absY: Double = abs(velocityY)
        // Zero translational velocity corresponds to UIKit's pinch-to-dismiss
        // gesture (`ZoomInteractiveDismissPinch`); below-fit pinches must
        // rubber-band inside `PhoneZoomingScrollView` and never dismiss.
        if absX < 1 && absY < 1 {
            return false
        }

        let leadingDistance: Double = isRightToLeft
            ? max(0, viewportWidth - locationX)
            : max(0, locationX)
        let towardBack: Double = isRightToLeft ? -velocityX : velocityX

        // Leading-edge swipe toward back always dismisses back to the cell.
        if leadingDistance < leadingEdgeBand && towardBack > 0 && absX >= absY {
            return true
        }

        // Downward or diagonal downward pull dismisses back to the cell.
        if velocityY > 0 && absY >= absX * downwardAxisRatio {
            return true
        }

        // Horizontal swipe away from the leading edge belongs to the pager when
        // multiple pages exist; on a single photo allow back-direction swipes.
        if absX > absY {
            return !hasMultiplePages && towardBack > 0
        }

        // Upward drag never dismisses the photo.
        return false
    }

    /// Whether `PhotoDismissPanGesture` should block or cancel an in-flight
    /// pull-down (multi-touch, zoomed, pinching, modal sheet, or—on the
    /// Moments modal route where `blocksWhenEditorFocused` is `true`—focused
    /// keyboard). `NavigationStack` routes pass `blocksWhenEditorFocused: false`
    /// so pulling down while typing still auto-saves and dismisses.
    public static func shouldBlockFallbackPan(
        hasMultipleTouches: Bool,
        isZoomed: Bool,
        isPinching: Bool,
        isEditorFocused: Bool,
        blocksWhenEditorFocused: Bool = true,
        hasPresentedSheet: Bool
    ) -> Bool {
        hasMultipleTouches
            || isZoomed
            || isPinching
            || (blocksWhenEditorFocused && isEditorFocused)
            || hasPresentedSheet
    }

    /// Which way a drag is heading when its pan asks to begin: its velocity,
    /// or its translation when it reports no velocity.
    ///
    /// The translation at that moment leaves out the 10 points UIKit needed to
    /// recognise the drag, so a very slow pull has moved well under a point.
    private static func heading(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> (x: Double, y: Double) {
        guard velocityX.isFinite, velocityY.isFinite, velocityX != 0 || velocityY != 0 else {
            return (translationX, translationY)
        }
        return (velocityX, velocityY)
    }

    private static func isDownwardPull(_ heading: (x: Double, y: Double)) -> Bool {
        heading.y > 0 && abs(heading.y) >= abs(heading.x) * downwardAxisRatio
    }

    /// Whether the photo pager's own pan may begin: never for a drag that
    /// `shouldBeginFallbackPan` reads as a pull down, nor for an upward one.
    public static func shouldBeginPaging(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> Bool {
        let direction = heading(
            translationX: translationX, translationY: translationY,
            velocityX: velocityX, velocityY: velocityY
        )
        if isDownwardPull(direction) { return false }
        return direction.y >= 0 || abs(direction.y) <= abs(direction.x)
    }

    /// Pure gesture gating rule for `PhotoDismissPanGesture` (used under Reduce
    /// Motion from Moments and on `NavigationStack` routes): blocked by what
    /// `shouldBlockFallbackPan` blocks, it begins only for downward (including
    /// diagonal downward) drags, however slow, so leading-edge back swipes and
    /// horizontal paging stay untouched.
    public static func shouldBeginFallbackPan(
        touchCount: Int,
        hasMultipleTouches: Bool,
        isZoomed: Bool,
        isPinching: Bool,
        isEditorFocused: Bool,
        blocksWhenEditorFocused: Bool = true,
        hasPresentedSheet: Bool,
        startX: Double,
        viewportWidth: Double,
        translationX: Double,
        translationY: Double,
        velocityX: Double = 0,
        velocityY: Double = 0,
        isRightToLeft: Bool,
        leadingEdgeBand: Double = 36
    ) -> Bool {
        guard touchCount == 1,
              !shouldBlockFallbackPan(
                hasMultipleTouches: hasMultipleTouches,
                isZoomed: isZoomed,
                isPinching: isPinching,
                isEditorFocused: isEditorFocused,
                blocksWhenEditorFocused: blocksWhenEditorFocused,
                hasPresentedSheet: hasPresentedSheet
              ),
              startX.isFinite,
              viewportWidth.isFinite,
              translationX.isFinite,
              translationY.isFinite else {
            return false
        }
        let direction = heading(
            translationX: translationX, translationY: translationY,
            velocityX: velocityX, velocityY: velocityY
        )
        let leadingDistance: Double = isRightToLeft
            ? max(0, viewportWidth - startX)
            : max(0, startX)
        if leadingDistance < leadingEdgeBand && abs(direction.x) >= abs(direction.y) {
            return false
        }
        return isDownwardPull(direction)
    }
}

/// Pure presentation metrics for the unified 120Hz iPhone `WritingPage`
/// fixed-viewport media stage, resting centered ↔ keyboard-up top-pinned
/// full-width photo choreography, and 1→9 line upward-growing floating overlay
/// composer (Item 106 Approved 1A).
public enum WritingComposerMetrics {
    /// Resting composer starts as a compact 1-line capsule so >90% of the
    /// full-viewport photo remains unobstructed.
    public static let initialLineLimit: Int = 1
    /// Grows upward smoothly to 9 lines before scrolling internally (Approved 1A).
    public static let maximumLineLimit: Int = 9
    /// SwiftUI vertical `TextField` line limit range (`1...9`).
    public static let lineLimitRange: ClosedRange<Int> = initialLineLimit...maximumLineLimit

    /// Whether an edit happened at the end of the words. An input method may
    /// replace the last letters there, so the last character counts too.
    public static func changedAtTheEnd(from old: String, to new: String) -> Bool {
        new.hasPrefix(old) || old.hasPrefix(new) || old.last != new.last
    }

    /// Fallback natural aspect ratio (`width / height`) used when a photo's
    /// dimensions are not yet known.
    public static let fallbackAspectRatio: Double = 4.0 / 3.0
    /// Minimum usable height (points) for the typing overlay card even on very
    /// compact screens or with a tall keyboard.
    public static let minimumTypingOverlayHeight: Double = 140
    /// Downward drag distance (points) on the floating capsule that dismisses
    /// the keyboard cleanly.
    public static let keyboardDismissDragDistance: Double = 24
    /// Downward flick velocity (points/second) on the floating capsule that
    /// dismisses the keyboard cleanly.
    public static let keyboardDismissVelocity: Double = 400
    /// Keeps the keyboard closed on initial push so the opening transition runs
    /// at 120Hz with >90% of the photo visible; tapping the capsule opens the
    /// keyboard immediately.
    public static let autoFocusOnInitialOpen: Bool = false
    /// Maximum height fraction for the floating reading overlay card over the
    /// unshrunk full-viewport photo (normal text sizes, collapsed place card).
    public static let readingMaxHeightFraction: Double = 0.42
    /// Top bar clearance reserved above the floating overlay card so Back /
    /// Favorite / Done buttons are never covered even at AX5 or expanded notes.
    public static let topBarClearance: Double = 88

    /// Returns whether a drag gesture on the floating composer capsule should
    /// dismiss the keyboard. Upward drags and non-finite inputs never trigger.
    public static func shouldDismissKeyboard(translationY: Double, velocityY: Double) -> Bool {
        let down: Double = translationY.isFinite ? max(0, translationY) : 0
        if down >= keyboardDismissDragDistance {
            return true
        }
        guard down > 0, velocityY.isFinite else { return false }
        return velocityY >= keyboardDismissVelocity
    }

    /// Fixed-viewport media stage dimensions: always 100% of the physical
    /// screen size regardless of `.typing` / `.reading` / fullscreen chrome or
    /// keyboard height, preventing vertical jumps and decode re-keying.
    public static func mediaViewportDimensions(
        screenWidth: Double,
        screenHeight: Double
    ) -> (width: Double, height: Double) {
        let width: Double = screenWidth.isFinite ? max(0, screenWidth) : 0
        let height: Double = screenHeight.isFinite ? max(0, screenHeight) : 0
        return (width, height)
    }

    /// Pure O(1) GPU vertical translation (`<= 0`) that glides a centered
    /// `.scaledToFit()` full-width photo upward while the keyboard is open so
    /// its top edge sits cleanly at `topClearance` right below `<` / `Done`
    /// without shrinking the photo or re-keying its decode.
    ///
    /// Tall portrait photos whose centered resting top Y is already above
    /// `topClearance` return `0` so their top never slides downward.
    public static func typingPhotoVerticalOffset(
        windowWidth: Double,
        windowHeight: Double,
        imageAspectRatio: Double?,
        topClearance: Double
    ) -> Double {
        guard windowWidth.isFinite, windowHeight.isFinite, topClearance.isFinite,
              windowWidth > 0, windowHeight > 0 else {
            return 0
        }
        let aspect: Double
        if let imageAspectRatio, imageAspectRatio.isFinite, imageAspectRatio > 0 {
            aspect = imageAspectRatio
        } else {
            aspect = fallbackAspectRatio
        }
        let fittedHeight: Double = min(windowHeight, windowWidth / aspect)
        let restingTopY: Double = (windowHeight - fittedHeight) / 2.0
        return min(0.0, topClearance - restingTopY)
    }

    /// Pure O(1) GPU vertical translation (`<= 0`) that centers a fitted photo
    /// inside the visible safe band between the top glass bar (`topClearance`)
    /// and the floating bottom card (`bottomOverlayHeight`), preventing the
    /// bottom card from covering landscape or square photos.
    ///
    /// Never pushes a photo downward (`<= 0`) and never pushes a photo's top
    /// edge above `topClearance` (tall portrait photos whose resting top is
    /// already above `topClearance` stay at `0`).
    public static func readingPhotoVerticalOffset(
        windowWidth: Double,
        windowHeight: Double,
        imageAspectRatio: Double?,
        topClearance: Double,
        bottomOverlayHeight: Double
    ) -> Double {
        guard windowWidth.isFinite, windowHeight.isFinite,
              topClearance.isFinite, bottomOverlayHeight.isFinite,
              windowWidth > 0, windowHeight > 0, bottomOverlayHeight > 0 else {
            return 0
        }
        let aspect: Double
        if let imageAspectRatio, imageAspectRatio.isFinite, imageAspectRatio > 0 {
            aspect = imageAspectRatio
        } else {
            aspect = fallbackAspectRatio
        }
        let fittedHeight: Double = min(windowHeight, windowWidth / aspect)
        let restingTopY: Double = (windowHeight - fittedHeight) / 2.0
        let restingCenterY: Double = windowHeight / 2.0
        let safeTop: Double = max(0, topClearance)
        let safeBottom: Double = max(safeTop, windowHeight - max(0, bottomOverlayHeight))
        let visibleCenterY: Double = (safeTop + safeBottom) / 2.0
        let desiredOffset: Double = visibleCenterY - restingCenterY
        let minOffset: Double = min(0.0, safeTop - restingTopY)
        return max(minOffset, min(0.0, desiredOffset))
    }

    /// Whether the fitted photo at `photoOffsetY` extends behind the top
    /// floating glass bar, so top bar controls use `.onPhoto` glass for legible
    /// contrast over dark full-bleed or tall portrait images.
    public static func topBarOverlapsPhoto(
        windowWidth: Double,
        windowHeight: Double,
        imageAspectRatio: Double?,
        photoOffsetY: Double,
        topBarBottomY: Double
    ) -> Bool {
        guard windowWidth.isFinite, windowHeight.isFinite,
              photoOffsetY.isFinite, topBarBottomY.isFinite,
              windowWidth > 0, windowHeight > 0 else {
            return false
        }
        let aspect: Double
        if let imageAspectRatio, imageAspectRatio.isFinite, imageAspectRatio > 0 {
            aspect = imageAspectRatio
        } else {
            aspect = fallbackAspectRatio
        }
        let fittedHeight: Double = min(windowHeight, windowWidth / aspect)
        let photoTopY: Double = (windowHeight - fittedHeight) / 2.0 + photoOffsetY
        return photoTopY < topBarBottomY
    }

    /// Safe maximum height for the upward-growing 1→9 line typing composer card
    /// above the keyboard so small screens and AX text sizes never cover `<` / `Done`.
    public static func typingOverlayMaxHeight(
        availableAboveKeyboard: Double,
        topClearance: Double
    ) -> Double {
        guard availableAboveKeyboard.isFinite, topClearance.isFinite, availableAboveKeyboard > 0 else {
            return minimumTypingOverlayHeight
        }
        return max(minimumTypingOverlayHeight, availableAboveKeyboard - max(0, topClearance))
    }

    /// Maximum height for the bottom floating reading overlay card over the
    /// unshrunk photo without mutating parent layout state.
    public static func readingOverlayMaxHeight(
        screenHeight: Double,
        isShowingPlaceDescription: Bool,
        isAccessibilitySize: Bool
    ) -> Double {
        let resolvedHeight: Double = screenHeight.isFinite ? max(0, screenHeight) : 0
        guard resolvedHeight > 0 else { return 0 }
        let safeCap: Double = max(180, resolvedHeight - topBarClearance)
        if isShowingPlaceDescription || isAccessibilitySize {
            return min(safeCap, max(220, resolvedHeight * 0.68))
        }
        return min(safeCap, max(180, resolvedHeight * readingMaxHeightFraction))
    }

    /// Returns adjacent photo IDs around `activeID` within `radius` (e.g.
    /// `radius: 1` returns `[i-1, i+1]`) in priority order (next first, then
    /// previous) for post-settle RAM pre-warming.
    public static func neighborPrefetchIDs(
        around activeID: String,
        in orderedPhotoIDs: [String],
        radius: Int = 1
    ) -> [String] {
        guard radius > 0, let index = orderedPhotoIDs.firstIndex(of: activeID) else {
            return []
        }
        var result: [String] = []
        var seen: Set<String> = [activeID]
        for step in 1...radius {
            let nextIndex: Int = index + step
            if orderedPhotoIDs.indices.contains(nextIndex) {
                let candidate: String = orderedPhotoIDs[nextIndex]
                if seen.insert(candidate).inserted {
                    result.append(candidate)
                }
            }
            let prevIndex: Int = index - step
            if orderedPhotoIDs.indices.contains(prevIndex) {
                let candidate: String = orderedPhotoIDs[prevIndex]
                if seen.insert(candidate).inserted {
                    result.append(candidate)
                }
            }
        }
        return result
    }
}

/// Pure rules for Apple Notes–style debounced draft saving and leave-triggered
/// AI organizing on the iPhone photo writing page (no explicit "Done" button).
public enum WritingAutosavePolicy {
    /// Pause while typing (1.2 s, within 1–2 s) before auto-saving the local
    /// draft without calling AI yet.
    public static let draftPauseMilliseconds: Int = 1_200
    public static let draftPauseSeconds: Double = Double(draftPauseMilliseconds) / 1_000.0

    /// True only when the draft save counter incremented for the *same* photo,
    /// preventing horizontal swipes onto another photo with a higher historical
    /// count from flashing "Draft saved" on an empty input.
    public static func didSaveDraftForSamePhoto(
        previousPhotoID: String,
        previousCount: Int,
        currentPhotoID: String,
        currentCount: Int
    ) -> Bool {
        previousPhotoID == currentPhotoID && currentCount > previousCount
    }
}

/// What leaving the editor should ask AI to do, comparing the sitting's
/// starting text against the final text after trimming surrounding whitespace.
public enum WritingCommitAction: Equatable, Sendable {
    /// Trimmed text did not change: never fire a duplicate AI request.
    case unchanged
    /// Text was cleared to blank: drop stale pending AI notes and do not call AI.
    case cleared
    /// Text changed and is non-empty: send the newly added (or rewritten) words to AI.
    case sendToAI(addedWords: String)

    public static func resolve(from before: String, to after: String) -> WritingCommitAction {
        let beforeTrimmed: String = before.trimmingCharacters(in: .whitespacesAndNewlines)
        let afterTrimmed: String = after.trimmingCharacters(in: .whitespacesAndNewlines)
        if beforeTrimmed == afterTrimmed {
            return .unchanged
        }
        if afterTrimmed.isEmpty {
            return .cleared
        }
        if !beforeTrimmed.isEmpty, afterTrimmed.hasPrefix(beforeTrimmed) {
            let suffix: String = String(afterTrimmed.dropFirst(beforeTrimmed.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty {
                return .sendToAI(addedWords: suffix)
            }
        }
        return .sendToAI(addedWords: afterTrimmed)
    }
}

/// Complete side-effect summary of leaving the iPhone photo memory editor,
/// resolved strictly from whether trimmed text changed since the sitting began.
///
/// Leaving without changing any characters closes quietly: no save, no
/// paper-plane animation, no haptic feedback, no AI request, and no status icon.
public struct WritingLeaveOutcome: Equatable, Sendable {
    public let commitAction: WritingCommitAction
    public let shouldSave: Bool
    public let shouldRequestAI: Bool
    public let shouldPlayPaperPlaneAndHaptic: Bool
    public let shouldShowStatusMark: Bool

    public init(
        commitAction: WritingCommitAction,
        shouldSave: Bool,
        shouldRequestAI: Bool,
        shouldPlayPaperPlaneAndHaptic: Bool,
        shouldShowStatusMark: Bool
    ) {
        self.commitAction = commitAction
        self.shouldSave = shouldSave
        self.shouldRequestAI = shouldRequestAI
        self.shouldPlayPaperPlaneAndHaptic = shouldPlayPaperPlaneAndHaptic
        self.shouldShowStatusMark = shouldShowStatusMark
    }

    public static func resolve(from before: String, to after: String) -> WritingLeaveOutcome {
        let action: WritingCommitAction = WritingCommitAction.resolve(from: before, to: after)
        switch action {
        case .unchanged:
            return WritingLeaveOutcome(
                commitAction: .unchanged,
                shouldSave: false,
                shouldRequestAI: false,
                shouldPlayPaperPlaneAndHaptic: false,
                shouldShowStatusMark: false
            )
        case .cleared:
            return WritingLeaveOutcome(
                commitAction: .cleared,
                shouldSave: true,
                shouldRequestAI: false,
                shouldPlayPaperPlaneAndHaptic: false,
                shouldShowStatusMark: false
            )
        case .sendToAI:
            return WritingLeaveOutcome(
                commitAction: action,
                shouldSave: true,
                shouldRequestAI: true,
                shouldPlayPaperPlaneAndHaptic: true,
                shouldShowStatusMark: true
            )
        }
    }
}

/// Pure rule for deciding whether leaving the editor should play the sent paper
/// plane animation and light haptic: only when a commit advanced `finishedNow`
/// beyond `lastFinishedCount`, the viewer is settling into reading mode (not
/// dismissing via Back or pull-down), and a non-empty own memory remains.
public enum WritingSentFeedbackPolicy {
    public struct Transition: Equatable, Sendable {
        public let nextLastFinishedCount: Int
        public let didCommitChangedText: Bool
        public let shouldPlayPaperPlaneAndHaptic: Bool

        public init(
            nextLastFinishedCount: Int,
            didCommitChangedText: Bool,
            shouldPlayPaperPlaneAndHaptic: Bool
        ) {
            self.nextLastFinishedCount = nextLastFinishedCount
            self.didCommitChangedText = didCommitChangedText
            self.shouldPlayPaperPlaneAndHaptic = shouldPlayPaperPlaneAndHaptic
        }
    }

    public static func resolve(
        lastFinishedCount: Int,
        finishedNow: Int,
        settleToReading: Bool,
        hasOwnMemory: Bool
    ) -> Transition {
        let didCommitChangedText: Bool = finishedNow > lastFinishedCount
        let nextCount: Int = didCommitChangedText ? finishedNow : lastFinishedCount
        return Transition(
            nextLastFinishedCount: nextCount,
            didCommitChangedText: didCommitChangedText,
            shouldPlayPaperPlaneAndHaptic: settleToReading && didCommitChangedText && hasOwnMemory
        )
    }
}
