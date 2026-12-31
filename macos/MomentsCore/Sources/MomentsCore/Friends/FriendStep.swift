// high-risk: sharing: sends photos and a person's existing words together to a chapter with friends
import Foundation

/// Photos and this person's existing words that go into a chapter in one step:
/// all of it lands, or nothing. More than `FriendPostLimit.measured` takes
/// several steps, each chosen by the person; nothing goes on by itself.
public struct FriendStep: Equatable, Sendable {
    public struct Photo: Equatable, Sendable {
        /// The photo in this person's library, which the offer names. It stays
        /// on the device. Nil for one that has no words here.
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

    /// In the order of selection.
    public var photos: [Photo]
    /// The whole offer as it was shown, also what isn't ticked.
    public var offer: FriendChapterWords?
    /// The IDs of the offered words that the person wants to come along.
    public var ticked: Set<String>

    public init(photos: [Photo], offer: FriendChapterWords? = nil, ticked: Set<String> = []) {
        self.photos = photos
        self.offer = offer
        self.ticked = ticked
    }

    /// The offered words that stand in the chapter already, by this person and
    /// at the same place: show them as there; they can't be sent again. A
    /// photo gets a new name each time, so the time it was taken tells whether
    /// words stand under another one. Nil if it can't be told just now.
    public func wordsAlreadyThere(in chapter: FriendChapterReading) -> Set<String>? {
        guard !chapter.unavailable.contains(where: {
            $0.kind == .entry && $0.reason == .notRead && ($0.creator == nil || $0.creator == chapter.me)
        }) else { return nil }
        let mine = chapter.entries.filter { $0.writer == chapter.me }
        return Set(offered.filter { item in
            mine.contains { $0.text == item.word.text && Self.mayBeSame($0.place, item.photo.map { photos[$0].time }) }
        }.map(\.word.id))
    }

    /// Words with a place that can't be read may stand anywhere.
    private static func mayBeSame(_ place: FriendChapterReading.Entry.Place, _ time: FriendPhotoTime?) -> Bool {
        switch (place, time) {
        case (.unreadablePhoto, _), (.chapter, nil): return true
        case (.chapter, _?), (.photo, nil): return false
        case (.photo(let id), let time?):
            guard case .taken = id.time, case .taken = time else { return true }
            return id.time == time
        }
    }

    /// The words that can go with these photos, in the order they are shown,
    /// each with its photo's place in `photos`.
    private var offered: [(word: FriendChapterWords.Word, photo: Int?)] {
        guard let offer else { return [] }
        let under = photos.indices.flatMap { index -> [(word: FriendChapterWords.Word, photo: Int?)] in
            guard let selection = offer.photos.first(where: { $0.photo.id == photos[index].libraryID }) else { return [] }
            return selection.words.map { ($0, index) }
        }
        return under + offer.chapter.map { ($0, nil) }
    }

    /// The post, with new names for the photos: every try needs its own.
    func post(to chapter: FriendChapterReading, zoneName: String, period: String) throws -> FriendPost {
        let libraryIDs = photos.compactMap(\.libraryID)
        guard Set(libraryIDs).count == libraryIDs.count else { throw FriendNotSent.sameTwice }
        let chosen = offered.filter { ticked.contains($0.word.id) }
        guard chosen.count == ticked.count else { throw FriendNotSent.notOffered }
        if !ticked.isEmpty {
            guard let there = wordsAlreadyThere(in: chapter) else { throw FriendNotSent.unread }
            guard there.isDisjoint(with: ticked) else { throw FriendNotSent.alreadyThere }
        }
        let ids = FriendPhotoID.newGroup(photos.map(\.time), period: period)
        guard ids.count == photos.count else { throw FriendNotSent.oldPhotoNames }
        return FriendPost(
            photos: zip(ids, photos).map { .init(id: $0, picture: $1.picture) },
            words: chosen.map { item in
                .init(
                    // The same for every try, so `MyWriting` holds the text once.
                    writingID: FilmHash.sha256Hex(Data("\(zoneName)|\(item.word.id)".utf8)),
                    text: item.word.text, target: item.photo.map { .newUnder(ids[$0]) } ?? .newInChapter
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
    public func send(
        _ step: FriendStep, seen: FriendWholeChapter, isStill: (FriendChapterWords) async -> Bool
    ) async throws -> FriendPostOutcome {
        guard let period = seen.reading.writers[account]?.period else { throw FriendNotSent.notOpen }
        let post = try step.post(to: seen.reading, zoneName: zone.zoneName, period: period)
        return try await self.post(post, seen: seen) {
            guard let offer = step.offer, !step.ticked.isEmpty else { return }
            let isSame = await isStill(offer)
            try Task.checkCancellation()
            guard isSame else { throw FriendNotSent.wordsChanged }
        }
    }
}
