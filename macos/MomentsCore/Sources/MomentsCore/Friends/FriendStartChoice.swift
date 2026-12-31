// high-risk: sharing: which photos and words of a chapter are offered to friends, ticked, and go out together
import Foundation

/// What the person chooses from when they start a chapter with friends, and
/// what they chose. Nothing here is sent; `FriendStartFlow` does that.
public struct FriendStartChoice: Equatable, Sendable {
    /// In the order they are shown.
    public struct Item: Equatable, Sendable {
        public let id: String
        public let isVideo: Bool

        public init(id: String, isVideo: Bool) {
            self.id = id
            self.isVideo = isVideo
        }
    }

    /// What goes out in one step.
    public struct Round: Equatable, Sendable {
        public let photos: [String]
        public let words: Set<String>
        /// What the copies really take.
        public let bytes: Int
    }

    public let items: [Item]
    /// The last one that could be read; nil until then. Before anything is
    /// sent it is asked whether it still holds.
    public private(set) var offer: FriendChapterWords?
    /// Photos that couldn't be loaded when they were prepared last.
    public private(set) var failed: Set<String> = []
    private var tickedPhotos: Set<String> = []
    private var tickedWords: Set<String> = []
    private var sent: Set<String> = []
    /// Words that were shown before, so that one the person took out stays out.
    private var shownBefore: Set<String> = []
    private var hasShown = false

    public init(items: [Item]) { self.items = items }

    /// Ticked at the start (the owner's decision). Whose photos these are
    /// can't be told in a library that others used, so there none is.
    /// - Returns: whether the words aren't those shown before.
    @discardableResult
    mutating func show(_ offer: FriendChapterWords?) -> Bool {
        guard let offer else { return false }
        let old = self.offer
        self.offer = offer
        let words = Set((offer.chapter + offer.photos.flatMap(\.words)).map(\.id))
        if !hasShown, offer.isOwnLibrary { tickedPhotos = Set(photos) }
        tickedWords = tickedWords.intersection(words).union(words.subtracting(shownBefore))
        shownBefore.formUnion(words)
        hasShown = true
        return old.map { $0.chapter != offer.chapter || $0.photos.flatMap(\.words) != offer.photos.flatMap(\.words) } ?? false
    }

    // MARK: What there is

    /// The person's own photos that can go in and didn't yet.
    public var photos: [String] {
        guard let offer else { return [] }
        let usable = Set(offer.photos.filter { $0.photo.isOwn == true && $0.photo.recentlyDeleted == false }.map(\.photo.id))
        return items.filter { !$0.isVideo && usable.contains($0.id) && !sent.contains($0.id) }.map(\.id)
    }

    /// Their words under a photo. The same text twice at one place is one.
    public func words(under photo: String) -> [FriendChapterWords.Word] {
        Self.once(offer?.photos.first { $0.photo.id == photo }?.words ?? [])
    }

    /// Their words about the chapter and its days.
    public var chapterWords: [FriendChapterWords.Word] { Self.once(offer?.chapter ?? []).filter { !sent.contains($0.id) } }

    public var omissions: FriendStartOmissions { FriendStartOmissions(items: items, offer: offer) }

    // MARK: What they take

    public func isTicked(photo id: String) -> Bool { tickedPhotos.contains(id) }
    public func isTicked(word id: String) -> Bool { tickedWords.contains(id) }
    mutating func toggle(photo id: String) { tickedPhotos.formSymmetricDifference([id]) }
    mutating func toggle(word id: String) { tickedWords.formSymmetricDifference([id]) }

    /// Words go along only with their photo.
    public var chosenPhotos: [String] { photos.filter(tickedPhotos.contains) }
    public var chosenWords: [FriendChapterWords.Word] {
        (chapterWords + chosenPhotos.flatMap(words)).filter { tickedWords.contains($0.id) }
    }
    public var isEmpty: Bool { chosenPhotos.isEmpty && chosenWords.isEmpty }

    // MARK: Rounds

    /// The photos to prepare for the next round. What couldn't be loaded is
    /// tried again after the others, so that it never holds them up.
    var next: [String] {
        let chosen = chosenPhotos
        return Array((chosen.filter { !failed.contains($0) } + chosen.filter(failed.contains)).prefix(FriendPostLimit.measured.photos))
    }

    /// As many of them as one step holds, and their words. Nil if none can go.
    /// - Parameter sizes: the bytes of each copy; one that is missing couldn't
    ///   be loaded.
    mutating func round(of ids: [String], sizes: [String: Int]) -> Round? {
        failed = failed.intersection(chosenPhotos).subtracting(ids).union(ids.filter { sizes[$0] == nil })
        var room = FriendRoundRoom(bytes: FriendPostLimit.measured.bytes, records: FriendRoundRoom.records)
        var words = Set(chapterWords.map(\.id).filter(tickedWords.contains).prefix(room.records))
        room.records -= words.count
        var photos: [String] = [], bytes = 0
        for id in ids {
            guard let size = sizes[id] else { continue }
            let own = self.words(under: id).map(\.id).filter(tickedWords.contains)
            guard room.take(bytes: size, records: 1 + own.count) else { break }
            photos.append(id)
            words.formUnion(own)
            bytes += size
        }
        return photos.isEmpty && words.isEmpty ? nil : Round(photos: photos, words: words, bytes: bytes)
    }

    /// The round is in the chapter.
    mutating func landed(_ round: Round) {
        sent.formUnion(round.photos)
        sent.formUnion(round.words)
    }

    private static func once(_ words: [FriendChapterWords.Word]) -> [FriendChapterWords.Word] {
        var texts: Set<String> = []
        return words.filter { texts.insert($0.text).inserted }
    }
}

/// What still fits into one step.
struct FriendRoundRoom {
    /// Photos and texts of one request, without the writer's own record.
    static let records = 399
    var bytes: Int
    var records: Int

    mutating func take(bytes size: Int, records count: Int) -> Bool {
        guard size <= bytes, count <= records else { return false }
        bytes -= size
        records -= count
        return true
    }
}

/// What of the chapter can't go along, counted for "Not included".
public struct FriendStartOmissions: Equatable, Sendable {
    public var partnersPhotos = 0
    public var partnersTexts = 0
    public var sealedTexts = 0
    public var videos = 0
    /// Nothing in the library is marked so by now: the rule knows the kind.
    public var privateTexts = 0
    /// iCloud has them differently, or not yet.
    public var syncingTexts = 0
    /// The person's own, for a reason of their own: nothing says who wrote
    /// them, or their photo doesn't go along.
    public var otherTexts = 0
    /// Not known to be the person's own just now, or deleted.
    public var otherPhotos = 0

    public var isEmpty: Bool { self == FriendStartOmissions() }

    init() {}

    init(items: [FriendStartChoice.Item], offer: FriendChapterWords?) {
        guard let offer else { return }
        let films = Set(items.filter(\.isVideo).map(\.id))
        videos = films.count
        for selection in offer.photos {
            if films.contains(selection.photo.id) {
                otherTexts += selection.words.count
            } else if selection.photo.isOwn == false {
                partnersPhotos += 1
            } else if selection.photo.isOwn == nil || selection.photo.recentlyDeleted != false {
                otherPhotos += 1
            }
        }
        for omission in offer.omissions {
            switch omission.reason {
            case .notOwn: partnersTexts += 1
            case .sealed: sealedTexts += 1
            case .privateText: privateTexts += 1
            case .unresolved, .unread: syncingTexts += 1
            // No words, or none that stand here now.
            case .blank, .earlierVersion, .pendingDeletion, .otherChapter, .photoNotChosen: break
            default: otherTexts += 1
            }
        }
    }
}
