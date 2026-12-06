/// The rule the sliced input read follows between photo slices: the library
/// must not have moved, and the task must not be cancelled. A read that fails it returns nil and
/// touches no further photo.
enum PagePrebuildSliceRule {
    /// Photos per slice: small enough that one slice of a 20 000-photo
    /// library stays well under a frame.
    static let sliceSize = 500

    static func readIsCurrent(
        startedAtPhotoPlaceRevision: Int,
        photoPlaceRevision: Int,
        startedAtVisibleGeneration: Int?,
        visibleGeneration: Int?,
        isCancelled: Bool
    ) -> Bool {
        guard !isCancelled else { return false }
        guard startedAtPhotoPlaceRevision == photoPlaceRevision else { return false }
        guard startedAtVisibleGeneration == visibleGeneration else { return false }
        return true
    }
}
