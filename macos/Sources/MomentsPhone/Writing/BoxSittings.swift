import Foundation

/// The library photos whose words were typed in the open writing box, oldest
/// first. Mostly one. When an owner stops sharing a photo while its box is
/// open, the page turns to the person's own copy or to the Recent photo, but
/// what was typed is still one box: a daily-only send takes all of it back
/// (and keeps what did not go out on this phone), leaving finishes all of it.
struct BoxSittings: Equatable {
    private(set) var photoIDs: [String] = []
    /// The library photo the page showed when the recipient sheet opened.
    private var sheetPhotoID: String?
    /// A send failed: until something is typed, the next try sends the same.
    private var isRetry = false

    /// A new box opened on this photo; nil for one outside the library.
    mutating func begin(on photoID: String?) {
        photoIDs = [photoID].compactMap { $0 }
        startAnew()
    }

    mutating func sheetOpened(on photoID: String?) {
        if !isRetry { sheetPhotoID = photoID }
    }

    mutating func sendFailed(on photoID: String?) {
        sheetPhotoID = photoID
        isRetry = true
    }

    /// Typed on, or the field opened again: a send is a new one.
    mutating func startAnew() {
        sheetPhotoID = nil
        isRetry = false
    }

    /// The library photo typed on last left while its box was open, and the
    /// page shows the Recent photo with nothing typed under it. Losing the
    /// field then is not the person leaving the box.
    func lostItsPhoto(isLocalOnly: Bool, isTypedUnderRecent: Bool, isOpen: (String) -> Bool) -> Bool {
        isLocalOnly && !isTypedUnderRecent && photoIDs.contains { isOpen($0) }
    }

    mutating func typed(on photoID: String) {
        startAnew()
        guard photoIDs.last != photoID else { return }
        photoIDs.removeAll { $0 == photoID }
        photoIDs.append(photoID)
    }

    /// The photo whose words a send takes, nil for a Recent photo's own. The
    /// send button takes what the field shows. The recipient sheet covers the
    /// field, so it sends what was there when it opened, also when that photo
    /// left meanwhile.
    func sending(shown: String?, fromSheet: Bool, isOpen: (String) -> Bool) -> String? {
        guard fromSheet || isRetry, let sheetPhotoID, isOpen(sheetPhotoID) else { return shown }
        return sheetPhotoID
    }
}
