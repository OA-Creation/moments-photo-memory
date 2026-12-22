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
    ///   - sharedChapterIDs: nil means every chapter is shared.
    ///   - isOnOtherPersonsCopy: the words are kept on the other person's copy
    ///     of the same photo, whatever chapter one's own copy is in.
    ///   - isOnlyOnThisPhone: the photo is not in the library, so its words
    ///     stay in this phone's settings and never sync.
    public static func resolve(
        account: SyncStatusFacts.Account,
        sharing: SyncStatusFacts.Sharing,
        isShareStateSettled: Bool,
        sharedChapterIDs: Set<String>?,
        chapterID: String?,
        isOnOtherPersonsCopy: Bool = false,
        isOnlyOnThisPhone: Bool = false
    ) -> WordsAudience {
        if isOnlyOnThisPhone { return .onlyMe }
        switch account {
        case .unavailableInThisBuild: return .onlyMe
        case .signedIn: break
        default: return .unsure
        }
        guard isShareStateSettled else { return .unsure }
        switch sharing {
        case .none: return .onlyMe
        case .joining: return .unsure
        case .invited, .joined: break
        }
        // A share without a chapter means the list has not arrived yet.
        if let sharedChapterIDs, sharedChapterIDs.isEmpty { return .unsure }
        let isShared: Bool
        if isOnOtherPersonsCopy {
            isShared = true
        } else if let chapterID {
            isShared = sharedChapterIDs?.contains(chapterID) ?? true
        } else {
            isShared = false
        }
        guard isShared else { return .onlyMe }
        return sharing == .joined ? .bothOfUs : .unsure
    }
}
