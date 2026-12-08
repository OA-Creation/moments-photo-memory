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
