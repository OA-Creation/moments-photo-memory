// high-risk: privacy: says whether the other person will see the words written on a photo
import Foundation

/// Who gets to read the words saved on a photo without sending them to Daily.
/// Saving is not private by itself: on a photo in a shared chapter the words
/// sync to the other person. When in doubt the answer is never `onlyMe`.
public enum WordsAudience: Equatable, Sendable {
    /// Only the person who writes them, on their own devices.
    case onlyMe
    /// The other person too: the photo is in a chapter they share.
    case bothOfUs
    /// Not known now, or about to change, so the page promises nothing.
    case unsure

    /// - Parameters:
    ///   - isShareStateSettled: the app has finished asking iCloud whether
    ///     anything is shared; until then "nothing is shared" proves nothing.
    ///   - sharedChapterIDs: the chapters chosen for sharing; nil means every one.
    ///   - zoneChapterIDs: the chapters the shared zone holds. The two arrive
    ///     separately, and words go out by what the zone holds, so a chapter
    ///     only the zone knows is not private.
    ///   - isOnOtherPersonsPhoto: the words are kept on a photo of the other
    ///     person's (or their copy of the same photo). They go out while the
    ///     zone holds that photo, whatever chapter it is in here.
    ///   - isPhotoUnplaced: the page does not find the photo in the library.
    ///     Its words become a memory once it is there, in whatever chapter.
    ///   - isChapterMissing: the photo says it is in a chapter this device does
    ///     not have. It can be the other person's, on a share joined on
    ///     another device that this one has not read yet.
    public static func resolve(
        account: SyncStatusFacts.Account,
        sharing: SyncStatusFacts.Sharing,
        isShareStateSettled: Bool,
        sharedChapterIDs: Set<String>?,
        zoneChapterIDs: Set<String>,
        chapterID: String?,
        isOnOtherPersonsPhoto: Bool = false,
        isPhotoUnplaced: Bool = false,
        isChapterMissing: Bool = false
    ) -> WordsAudience {
        switch account {
        case .unavailableInThisBuild: return .onlyMe
        case .signedIn: break
        default: return .unsure
        }
        guard isShareStateSettled, !isChapterMissing else { return .unsure }
        switch sharing {
        case .none: return .onlyMe
        case .joining: return .unsure
        case .invited, .joined: break
        }
        if isPhotoUnplaced { return .unsure }
        // A share without a chapter means the list has not arrived yet.
        if let sharedChapterIDs, sharedChapterIDs.isEmpty { return .unsure }
        let isShared: Bool
        if isOnOtherPersonsPhoto {
            isShared = true
        } else if let chapterID {
            isShared = sharedChapterIDs?.contains(chapterID) ?? true
        } else {
            isShared = false
        }
        guard isShared else {
            return chapterID.map(zoneChapterIDs.contains) == true ? .unsure : .onlyMe
        }
        return sharing == .joined ? .bothOfUs : .unsure
    }
}
