// high-risk: sharing: what of a person's own chapter is filled in for them before they add it to one with friends
import Foundation

/// What stands on the page when somebody brings words and photos from a chapter
/// of their own into one that is shared already. Only what is certain is filled
/// in; the person changes and confirms all of it, and then it goes out as a
/// `FriendStep`.
public struct FriendBringing: Equatable, Sendable {
    /// By the ID of the words: under which photo of the chapter they go. Words
    /// about the chapter itself need none.
    public private(set) var places: [String: FriendStep.Place] = [:]
    /// Ticked at the start.
    public private(set) var ticked: Set<String> = []
    /// This person's own photos that aren't in the chapter, by library ID, in
    /// the order of the offer. Ticked at the start.
    public private(set) var newPhotos: [String] = []
    /// The same in a library that may be somebody else's, too: not ticked.
    public private(set) var unsurePhotos: [String] = []
    /// Library IDs with the photos it may be, best first. Neither the photo nor
    /// its words are ticked before the person has said which one it is.
    public private(set) var asks: [String: [FriendPhotoID]] = [:]
    /// Somebody else's photos that aren't in the chapter: they can't go along,
    /// so their words only go where the person puts them.
    public private(set) var withoutPlace: [String] = []
    /// The same words at the same place as others that are ticked, for example
    /// of a photo that is in the library twice. Not ticked; a step takes only one.
    public private(set) var repeated: Set<String> = []
    /// Words that stand there already. They can't be ticked.
    public private(set) var alreadyThere: Set<String> = []
    /// Words that may stand there already, for example under a photo that was
    /// taken out or can't be seen: not ticked, and ticking them needs the person's word that
    /// they aren't there (`FriendStep.notThere`).
    public private(set) var maybeThere: Set<String> = []
    /// For the step: words that only look as if they may be there. Their photo
    /// was compared with the one they stand under, and it is another.
    public private(set) var notThere: Set<String> = []

    /// Nil if the chapter has to be read again first.
    /// - Parameters:
    ///   - offer: made with `isBringing`.
    ///   - own: every photo of the person's chapter that can be told by its
    ///     look. One that is missing is asked about.
    ///   - looks: of the pictures in the chapter that could be opened.
    ///   - sent: by library ID, photos that this device added itself. Which one
    ///     each of them is is known, so none of them is any other photo of the
    ///     library, however alike they are. One that isn't seen there any
    ///     more is asked about, never new.
    public init?(
        offer: FriendChapterWords, own: [FriendPhotoMatcher.Own], chapter: FriendChapterReading,
        looks: [FriendPhotoID: FriendPhotoMatcher.Look], sent: [String: FriendPhotoID] = [:]
    ) {
        let known = Set(sent.values)
        var compared = FriendPhotoMatcher.compare(own, in: chapter, looks: looks, except: known)
        for id in compared.keys { compared[id]?.others.formUnion(known.filter { $0 != sent[id] }) }
        for (id, photo) in sent { compared[id]?.match = chapter.photos.contains { $0.id == photo } ? .sure(photo) : .ask([]) }
        for selection in offer.photos {
            let id = selection.photo.id
            guard selection.photo.recentlyDeleted == false, let isOwn = selection.photo.isOwn else { continue }
            switch compared[id]?.match ?? .ask([]) {
            case .sure(let photo):
                for word in selection.words {
                    places[word.id] = .photo(photo)
                    ticked.insert(word.id)
                }
            case .ask(let photos):
                // Somebody else's photo without words has nothing to bring.
                if isOwn || !selection.words.isEmpty { asks[id] = photos }
            case .none:
                if isOwn, !offer.isOwnLibrary {
                    unsurePhotos.append(id)
                } else if isOwn {
                    newPhotos.append(id)
                    ticked.formUnion(selection.words.map(\.id))
                } else if !selection.words.isEmpty {
                    withoutPlace.append(id)
                }
            }
        }
        ticked.formUnion(offer.chapter.map(\.id))
        let noPicture = SyncAssetRef(sha256: "", byteCount: 0, pixelWidth: 0, pixelHeight: 0)
        let photos = own.filter { newPhotos.contains($0.libraryID) }
            .map { FriendStep.Photo(libraryID: $0.libraryID, time: $0.time, picture: noPicture) }
        let step = FriendStep(photos: photos, offer: offer, places: places)
        guard let standing = step.standing(in: chapter) else { return nil }
        alreadyThere = standing.already
        let mine = Dictionary(grouping: chapter.entries.filter { $0.writer == chapter.me }, by: \.text)
        for selection in offer.photos {
            let others = compared[selection.photo.id]?.others ?? []
            for word in selection.words where standing.maybe.contains(word.id) {
                let isElsewhere = (mine[word.text] ?? []).allSatisfy { entry in
                    if case .photo(let id) = entry.place { return others.contains(id) }
                    return false
                }
                if isElsewhere { notThere.insert(word.id) }
            }
        }
        maybeThere = standing.maybe.subtracting(notThere)
        ticked.subtract(alreadyThere)
        ticked.subtract(maybeThere)
        repeated = step.repeated(ticked)
        ticked.subtract(repeated)
    }
}
