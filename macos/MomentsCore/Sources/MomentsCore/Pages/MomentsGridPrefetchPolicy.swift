import Foundation

/// How many thumbnails the iPhone warms at once ahead of the grids (the
/// Moments grid's collection view asks for the photos about to scroll in;
/// `PhoneThumbnails.prefetch` loads them): `2...4` workers, no PhotoKit
/// preheat.
public enum MomentsGridPrefetchPolicy {
    /// Minimum concurrent prefetch workers.
    public static let minConcurrency = 2
    /// Maximum concurrent prefetch workers.
    public static let maxConcurrency = 4
    /// Default concurrent prefetch workers (`2...4`).
    public static let defaultConcurrency = 3

    /// Clamps a requested concurrency level into `minConcurrency...maxConcurrency`.
    public static func clampedConcurrency(_ requested: Int) -> Int {
        min(max(requested, minConcurrency), maxConcurrency)
    }
}
