import Foundation

/// The library photos whose words were typed in the open writing box, oldest
/// first. Mostly one. When an owner stops sharing a photo while its box is
/// open, the page turns to the person's own copy or to the Recent photo, but
/// what was typed is still one box: a daily-only send takes all of it back,
/// and leaving the box finishes all of it.
struct BoxSittings: Equatable {
    private(set) var photoIDs: [String] = []
    /// The field was opened again after its photo left: a send takes what the
    /// field shows, though the earlier words still belong to this box.
    private var showsNewField = false

    /// A new box opened on this photo; nil for one outside the library.
    mutating func begin(on photoID: String?) {
        photoIDs = [photoID].compactMap { $0 }
        showsNewField = false
    }

    mutating func reopenedWithoutPhoto() { showsNewField = true }

    /// The library photo typed on last left while its box was open, and the
    /// page shows the Recent photo with nothing typed under it. Losing the
    /// field then is not the person leaving the box.
    func lostItsPhoto(isLocalOnly: Bool, isTypedUnderRecent: Bool, isOpen: (String) -> Bool) -> Bool {
        isLocalOnly && !isTypedUnderRecent && photoIDs.contains { isOpen($0) }
    }

    mutating func typed(on photoID: String) {
        showsNewField = false
        guard photoIDs.last != photoID else { return }
        photoIDs.removeAll { $0 == photoID }
        photoIDs.append(photoID)
    }

    /// The photo whose words a send takes: the one typed on last, also when
    /// the page shows another by now. Nil for a Recent photo's own words.
    func sending(shown: String?, isTypedUnderRecent: Bool, isOpen: (String) -> Bool) -> String? {
        if isTypedUnderRecent || showsNewField { return shown }
        return photoIDs.last { isOpen($0) } ?? shown
    }
}
