import Foundation

/// The library photos whose words were typed in the open writing box, oldest
/// first. Mostly one. When an owner stops sharing a photo while its box is
/// open, the page turns to the person's own copy or to the Recent photo, but
/// what was typed is still one box: a daily-only send takes all of it back,
/// and leaving the box finishes all of it.
struct BoxSittings: Equatable {
    private(set) var photoIDs: [String] = []

    /// A new box opened on this photo; nil for one outside the library.
    mutating func begin(on photoID: String?) {
        photoIDs = [photoID].compactMap { $0 }
    }

    mutating func typed(on photoID: String) {
        guard photoIDs.last != photoID else { return }
        photoIDs.removeAll { $0 == photoID }
        photoIDs.append(photoID)
    }

    /// The photo whose words a send takes: the one typed on last, also when
    /// the page shows another by now. Nil for a Recent photo's own words.
    func sending(shown: String?, isTypedUnderRecent: Bool, isOpen: (String) -> Bool) -> String? {
        if isTypedUnderRecent { return shown }
        return photoIDs.last { isOpen($0) } ?? shown
    }
}
