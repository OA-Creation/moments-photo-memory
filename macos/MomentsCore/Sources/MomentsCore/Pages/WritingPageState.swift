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

    public init(
        id: String,
        memoryID: String,
        text: String,
        isOwn: Bool,
        isUnsent: Bool,
        isOpened: Bool
    ) {
        self.id = id
        self.memoryID = memoryID
        self.text = text
        self.isOwn = isOwn
        self.isUnsent = isUnsent
        self.isOpened = isOpened
    }
}

/// A lightweight input describing a stored memory before `WritingPageLayout`
/// orders and filters it.
public struct WritingMemoryInput: Equatable, Sendable {
    public let memoryID: String
    public let text: String
    public let isOwn: Bool

    public init(memoryID: String, text: String, isOwn: Bool) {
        self.memoryID = memoryID
        self.text = text
        self.isOwn = isOwn
    }
}

/// Pure presentation rules for the iPhone writing page: which mode it opens
/// in, how both people's memories are ordered, when the sharp photo may fade
/// in, and how a photo's luminance is averaged for the sent paper plane.
public enum WritingPageLayout {
    /// Synthetic identifier used briefly when this person has just written a
    /// new memory and the shelf has not rebuilt its snapshot yet.
    public static let pendingOwnMemoryID = "local-own-memory"

    /// Decides whether opening a photo starts ready to type (B1) or reading
    /// settled memories (B2).
    ///
    /// - Opening from a notification about a specific memory always lands in
    ///   reading mode so the referenced memory is shown immediately.
    /// - Returning to a photo with an in-progress draft resumes typing.
    /// - Otherwise, a photo without this person's own memory opens directly in
    ///   typing mode ("tap a photo, start typing"), while a photo this person
    ///   already wrote on opens in reading mode.
    public static func initialMode(
        openedMemoryID: String?,
        hasActiveDraft: Bool,
        hasOwnMemory: Bool
    ) -> WritingPageMode {
        if let openedMemoryID, !openedMemoryID.isEmpty {
            return .reading
        }
        if hasActiveDraft {
            return .typing
        }
        return hasOwnMemory ? .reading : .typing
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
                isOpened: openedMemoryID != nil && entry.memoryID == openedMemoryID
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
