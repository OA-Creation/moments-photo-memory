// high-risk: privacy: says whether the other person can see a photo and the words below it
import Foundation

/// Who can see an open photo and the words below it, for the one small line
/// under its place. Nil from ``resolve`` means the page says nothing: nothing
/// is shared, or this device cannot tell.
public enum PhotoAudience: Equatable, Sendable, CaseIterable {
    case bothOfUs
    case onlyMe
    /// In a shared chapter, and the invitation is not accepted yet.
    case afterJoining
    /// The other person sees the photo and that something was written, not the
    /// words, until they write too.
    case wordsSealed
    /// It is shared, and not certainly with today's partner alone. Never an
    /// answer of ``resolve``: ``PeopleAudience`` gives it.
    case morePeople

    /// Whether the pages may say "only you can see this" and "written here,
    /// only you can see it", and the iPhone's writing page "Only me" next to
    /// its send button. Off for now, though the approved mock-ups have them:
    /// a device cannot tell that nobody else has the photo. A circle left
    /// before this device began to keep track (`DailySentPhotos` in the apps)
    /// looks like one that never was, and what another device just sent or
    /// shared is not known until it arrives. To bring the words back, set this
    /// to true; the rules below for when to say them are kept and tested.
    public static let saysOnlyMe = false

    /// - Parameters:
    ///   - words: who reads what is written on this photo (``WordsAudience``).
    ///   - isPhotoInSharedZone: whether the shared zone holds the photo as far
    ///     as this device knows; nil when it does not know. It can hold a
    ///     photo that has left its shared chapter, and not yet hold one that
    ///     was just added, so the chapter alone proves neither line.
    ///   - mayBeInDaily: other people have a copy of the photo in Daily, or
    ///     this device cannot rule that out.
    ///   - isChapterShared: the photo's chapter is chosen for sharing.
    ///   - saysOnlyMe: ``saysOnlyMe``; only tests pass another value.
    public static func resolve(
        sharing: SyncStatusFacts.Sharing,
        words: WordsAudience,
        isPhotoInSharedZone: Bool?,
        isChapterShared: Bool,
        areOwnWordsSealed: Bool,
        mayBeInDaily: Bool,
        saysOnlyMe: Bool = PhotoAudience.saysOnlyMe
    ) -> PhotoAudience? {
        guard sharing == .joined || sharing == .invited, let isPhotoInSharedZone else { return nil }
        switch words {
        case .bothOfUs:
            guard isPhotoInSharedZone else { return nil }
            return areOwnWordsSealed ? .wordsSealed : .bothOfUs
        case .onlyMe:
            return !saysOnlyMe || isPhotoInSharedZone || mayBeInDaily ? nil : .onlyMe
        case .unsure:
            return sharing == .invited && isChapterShared ? .afterJoining : nil
        }
    }

    /// The line above the words being written, about those words: only what
    /// ``resolve`` would say of the photo, and only if the people the send
    /// button is set to agree with it.
    public static func whileWriting(
        sharing: SyncStatusFacts.Sharing,
        words: WordsAudience,
        isPhotoInSharedZone: Bool?,
        sendingTo recipients: [DailyRecipient],
        areOwnWordsSealed: Bool,
        saysOnlyMe: Bool = PhotoAudience.saysOnlyMe
    ) -> PhotoAudience? {
        let sent = recipients.filter { $0 != .onlyMe }
        switch resolve(
            sharing: sharing, words: words, isPhotoInSharedZone: isPhotoInSharedZone,
            isChapterShared: false, areOwnWordsSealed: areOwnWordsSealed,
            mayBeInDaily: false, // about the words written here, not the copy in Daily
            saysOnlyMe: saysOnlyMe
        ) {
        case .bothOfUs: return sent.allSatisfy { $0 == .couple } ? .bothOfUs : nil
        case .onlyMe: return sent.isEmpty ? .onlyMe : nil
        case .afterJoining, .wordsSealed, .morePeople, nil: return nil
        }
    }
}
