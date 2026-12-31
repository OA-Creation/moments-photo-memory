// high-risk: sharing: sends photos and a person's existing words together to a chapter with friends
import Foundation

/// Photos and this person's existing words that go into a chapter in one step:
/// all of it lands, or nothing. More than `FriendPostLimit.measured` takes
/// several steps, each chosen by the person; nothing goes on by itself.
public struct FriendStep: Equatable, Sendable {
    public struct Photo: Equatable, Sendable {
        /// The photo in this person's library, which the offer names. The ID
        /// stays on the device. Nil for one that has no words here.
        public var libraryID: String?
        public var time: FriendPhotoTime
        /// The clean copy.
        public var picture: SyncAssetRef

        public init(libraryID: String?, time: FriendPhotoTime, picture: SyncAssetRef) {
            self.libraryID = libraryID
            self.time = time
            self.picture = picture
        }
    }

    /// Where words go that don't stay under a photo of this step.
    public enum Place: Hashable, Sendable {
        /// One that already stands in the chapter.
        case photo(FriendPhotoID)
        /// The beginning of the chapter.
        case chapter
    }

    /// Words that stand in the chapter, or may. `maybe` is the person's to say.
    public struct Standing: Equatable, Sendable {
        public var already: Set<String> = []
        public var maybe: Set<String> = []
    }

    /// In the order of selection.
    public var photos: [Photo]
    /// The whole offer as it was shown, also what isn't ticked.
    public var offer: FriendChapterWords?
    /// The IDs of the offered words that the person wants to come along.
    public var ticked: Set<String>
    /// By the ID of the words: what the person confirmed. Without an entry,
    /// words go under their own photo, if it is in this step.
    public var places: [String: Place]
    /// Words that `Standing` calls `maybe` and that aren't there: the person
    /// said so, or `FriendBringing` compared the photos.
    public var notThere: Set<String>

    public init(
        photos: [Photo], offer: FriendChapterWords? = nil, ticked: Set<String> = [], places: [String: Place] = [:],
        notThere: Set<String> = []
    ) {
        self.photos = photos
        self.offer = offer
        self.ticked = ticked
        self.places = places
        self.notThere = notThere
    }

    /// The offered words that this person's own entries say already: at the
    /// same place they are there and can't be sent again. Anywhere else they
    /// may be, since a photo gets a new name each time, and the one from before
    /// may be gone or have had another time. `FriendBringing` settles it where
    /// the photos can be compared. Nil if it can't be told just now.
    public func standing(in chapter: FriendChapterReading) -> Standing? {
        guard !chapter.unavailable.contains(where: {
            $0.kind == .entry && $0.reason == .notRead && ($0.creator == nil || $0.creator == chapter.me)
        }) else { return nil }
        let mine = Dictionary(grouping: chapter.entries.filter { $0.writer == chapter.me }, by: \.text)
        var standing = Standing()
        for item in offered {
            guard let entries = mine[item.word.text] else { continue }
            if entries.contains(where: { isThere($0.place, item.place) }) {
                standing.already.insert(item.word.id)
            } else {
                standing.maybe.insert(item.word.id)
            }
        }
        return standing
    }

    private func isThere(_ place: FriendChapterReading.Entry.Place, _ target: Target) -> Bool {
        switch (place, target) {
        case (.photo(let id), .placed(.photo(let other))): id == other
        case (.chapter, .placed(.chapter)): true
        default: false
        }
    }

    /// Of these words, those that say the same at the same place as one before
    /// them.
    func repeated(_ ids: Set<String>) -> Set<String> {
        var seen: Set<Said> = []
        return Set(offered.filter { ids.contains($0.word.id) && !seen.insert(Said(text: $0.word.text, place: $0.place)).inserted }.map(\.word.id))
    }

    private struct Said: Hashable {
        let text: String
        let place: Target
    }

    private enum Target: Hashable {
        /// By its place in `photos`.
        case new(Int)
        case placed(Place)
    }

    /// The words that have a place, in the order they are shown.
    private var offered: [(word: FriendChapterWords.Word, place: Target)] {
        guard let offer else { return [] }
        let under = offer.photos.flatMap { selection in
            let index = photos.firstIndex { $0.libraryID == selection.photo.id }
            return selection.words.compactMap { word in
                (places[word.id].map(Target.placed) ?? index.map(Target.new)).map { (word: word, place: $0) }
            }
        }
        return under + offer.chapter.map { ($0, .placed(places[$0.id] ?? .chapter)) }
    }

    /// The post, with new names for the photos: every try needs its own.
    func post(to chapter: FriendChapterReading, zoneName: String, period: String) throws -> FriendPost {
        let libraryIDs = photos.compactMap(\.libraryID)
        guard Set(libraryIDs).count == libraryIDs.count else { throw FriendNotSent.sameTwice }
        // Nobody shares a photo that isn't theirs, or that they deleted.
        guard offer?.photos.contains(where: {
            libraryIDs.contains($0.photo.id) && ($0.photo.isOwn != true || $0.photo.recentlyDeleted != false)
        }) != true else { throw FriendNotSent.notOffered }
        let chosen = offered.filter { ticked.contains($0.word.id) }
        guard chosen.count == ticked.count else { throw FriendNotSent.notOffered }
        guard repeated(ticked).isEmpty else { throw FriendNotSent.sameTwice }
        if !ticked.isEmpty {
            guard let standing = standing(in: chapter) else { throw FriendNotSent.unread }
            guard standing.already.isDisjoint(with: ticked) else { throw FriendNotSent.alreadyThere }
            guard standing.maybe.subtracting(notThere).isDisjoint(with: ticked) else { throw FriendNotSent.mayBeThere }
        }
        let ids = FriendPhotoID.newGroup(photos.map(\.time), period: period)
        guard ids.count == photos.count else { throw FriendNotSent.oldPhotoNames }
        return FriendPost(
            photos: zip(ids, photos).map { .init(id: $0, picture: $1.picture) },
            words: chosen.map { item in
                let target: FriendPost.Words.Target = switch item.place {
                case .new(let index): .newUnder(ids[index])
                case .placed(.photo(let id)): .newUnder(id)
                case .placed(.chapter): .newInChapter
                }
                return .init(
                    // The same for every try, so `MyWriting` holds the text once.
                    writingID: FilmHash.sha256Hex(Data("\(zoneName)|\(item.word.id)".utf8)),
                    text: item.word.text, target: target, isBrought: true
                )
            }
        )
    }
}

extension FriendSender {
    /// Sends the step once. When it throws, nothing was sent; `busy` from the
    /// journal means that an earlier post must be finished first (`finish`).
    /// - Parameter isStill: reads the library and iCloud again and says whether
    ///   exactly this offer would still be made (`FriendWordsOffer.isStill`);
    ///   no if it can't tell. Asked last, and only if words go along.
    /// - Parameter naming: what goes, with its new names, before it goes.
    public func send(
        _ step: FriendStep, seen: FriendWholeChapter, naming: (FriendPost) -> Void = { _ in }, isStill: (FriendChapterWords) async -> Bool
    ) async throws -> FriendPostOutcome {
        guard let period = seen.reading.writers[account]?.period else { throw FriendNotSent.notOpen }
        let post = try step.post(to: seen.reading, zoneName: zone.zoneName, period: period)
        naming(post)
        return try await self.post(post, seen: seen) {
            guard let offer = step.offer, !step.ticked.isEmpty else { return }
            let isSame = await isStill(offer)
            try Task.checkCancellation()
            guard isSame else { throw FriendNotSent.wordsChanged }
        }
    }
}
