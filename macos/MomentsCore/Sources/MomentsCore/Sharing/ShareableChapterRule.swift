import Foundation

/// Which chapters a person may offer to share with their partner, used by both
/// the Mac (Settings › Sharing & iCloud) and the iPhone (sharing pickers and the
/// Chapters card menu) so the two lists cannot drift apart.
///
/// A chapter is shareable when it holds at least one of this person's own
/// photos: a partner-only chapter cannot be shared onward. Whether a chapter
/// was made automatically (its suggestion status) does not matter; every
/// automatic chapter keeps that status for good since the confirm step was
/// removed, so filtering on it hid every imported chapter on the Mac.
public enum ShareableChapterRule {
    /// - Parameter photoIsOwn: for each photo in the chapter, whether it is
    ///   this person's own photo.
    public static func isShareable<S: Sequence>(photoIsOwn: S) -> Bool where S.Element == Bool {
        photoIsOwn.contains(true)
    }

    /// The IDs of the shareable chapters, in the given order.
    public static func shareableIDs<Chapter>(
        _ chapters: [Chapter],
        id: (Chapter) -> String,
        photoIsOwn: (Chapter) -> [Bool]
    ) -> [String] {
        chapters.compactMap { isShareable(photoIsOwn: photoIsOwn($0)) ? id($0) : nil }
    }

    /// The preselected chapter IDs that the list can show as chosen; IDs of
    /// chapters that are not shareable are dropped.
    public static func applicablePreselection(_ preselected: Set<String>, shareableIDs: [String]) -> Set<String> {
        preselected.intersection(shareableIDs)
    }
}
