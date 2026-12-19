import Foundation

/// How many pixels a photo needs for its frame in a printed memory book, and
/// whether the copy an export could get is too small for it.
///
/// The PDF is laid out in points (1/72 inch). A photo is fetched at 300 dpi
/// for the size it is drawn at, capped so one photo never decodes larger
/// than PhotoKit's own limit for a single request.
public enum MemoryBookPrintSize {
    /// Print resolution a photo is fetched at.
    public static let dpi: Double = 300
    /// Longest edge ever asked for, whatever the frame (PhotoKit's cap).
    public static let maxLongEdge = 4_096
    /// Smallest edge asked for, so a tiny frame still gets a usable picture.
    public static let minLongEdge = 64
    /// A fallback copy at less than this share of the needed pixels (150 dpi
    /// at the default 300) is counted as lower quality and reported.
    public static let acceptableShare: Double = 0.5

    /// The pixel size (width, height) to ask for a photo of `aspectRatio`
    /// (width over height; 4:3 when unknown) drawn in a `frameWidth` by
    /// `frameHeight` point frame. `fills`: the photo is cropped to cover the
    /// frame (the cover) rather than fitted inside it.
    public static func targetPixels(
        frameWidth: Double,
        frameHeight: Double,
        aspectRatio: Double?,
        fills: Bool,
        dpi: Double = dpi
    ) -> (width: Int, height: Int) {
        let ratio = aspectRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 4.0 / 3.0
        let frameW = max(frameWidth, 0), frameH = max(frameHeight, 0)
        // Drawn size in points: the photo scaled to fit (or fill) the frame.
        let scale = fills ? max(frameW / ratio, frameH) : min(frameW / ratio, frameH)
        let drawnW = ratio * scale, drawnH = scale
        var width = drawnW / 72 * dpi, height = drawnH / 72 * dpi
        let long = max(width, height)
        guard long.isFinite, long > 0 else {
            return ratio >= 1
                ? (minLongEdge, max(1, Int((Double(minLongEdge) / ratio).rounded())))
                : (max(1, Int((Double(minLongEdge) * ratio).rounded())), minLongEdge)
        }
        let clamped = min(max(long, Double(minLongEdge)), Double(maxLongEdge))
        width *= clamped / long
        height *= clamped / long
        return (max(1, Int(width.rounded(.up))), max(1, Int(height.rounded(.up))))
    }

    /// The longest edge of `targetPixels`.
    public static func neededLongEdge(
        frameWidth: Double,
        frameHeight: Double,
        aspectRatio: Double?,
        fills: Bool,
        dpi: Double = dpi
    ) -> Int {
        let size = targetPixels(frameWidth: frameWidth, frameHeight: frameHeight, aspectRatio: aspectRatio, fills: fills, dpi: dpi)
        return max(size.width, size.height)
    }

    /// Where a placed photo's picture came from.
    public enum Outcome: Equatable, Sendable {
        /// The full-quality copy at the size the frame needs (from this Mac
        /// or downloaded from iCloud Photos).
        case full
        /// The full copy could not be had; a smaller copy on this Mac is good
        /// enough for the frame.
        case fallbackGoodEnough
        /// The full copy could not be had and the best copy here is too small
        /// for the frame: the export tells the person how many.
        case fallbackLowQuality
        /// Nothing could be read.
        case missing
    }

    /// Decides how a placed photo counts once the export tried for the full
    /// copy (`fullCopyLongEdge`, nil when it failed) and then for the best
    /// copy on this Mac (`fallbackLongEdge`, nil when there was none).
    public static func outcome(
        fullCopyLongEdge: Int?,
        fallbackLongEdge: Int?,
        neededLongEdge: Int
    ) -> Outcome {
        if let full = fullCopyLongEdge, full > 0 { return .full }
        guard let fallback = fallbackLongEdge, fallback > 0 else { return .missing }
        return Double(fallback) >= Double(neededLongEdge) * acceptableShare ? .fallbackGoodEnough : .fallbackLowQuality
    }

    /// Whether the outcome goes into the "lower quality" count.
    public static func isLowerQuality(_ outcome: Outcome) -> Bool {
        outcome == .fallbackLowQuality || outcome == .missing
    }
}
