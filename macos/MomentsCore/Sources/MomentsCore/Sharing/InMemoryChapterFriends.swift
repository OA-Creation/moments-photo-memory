// high-risk: sharing: a made-up stand-in for chapters shared with friends; it holds and sends nothing real
import Foundation
import Observation

/// ``ChapterFriends`` with made-up chapters and no iCloud, for previews, UI
/// tests and pages under construction. Set ``isOffline`` or ``nextError`` to
/// see what a page does then.
@MainActor
@Observable
public final class InMemoryChapterFriends: ChapterFriends {
    public var isEnabled = true
    public private(set) var chapters: [FriendChapter]
    /// Kept acts wait and direct ones throw, until ``refresh()`` after it ends.
    public var isOffline = false {
        didSet {
            guard isOffline != oldValue else { return }
            for index in chapters.indices where chapters[index].state != .stopping { chapters[index].state = isOffline ? .offline(since: now()) : .upToDate }
        }
    }
    /// Thrown once by the next call that can throw.
    public var nextError: ChapterFriendsError?
    public var invitation = ChapterInvitation(ownerName: "Ben", chapterName: "Ben's birthday")
    public var offers: [String: ChapterOffer]
    @ObservationIgnored public var pictures: (String) -> Data?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lastNumber = 0

    public init(
        chapters: [FriendChapter]? = nil, offers: [String: ChapterOffer]? = nil,
        pictures: @escaping (String) -> Data? = { _ in nil }, now: @escaping () -> Date = { .now }
    ) {
        self.chapters = chapters ?? [Self.mine, Self.fromAFriend]
        self.offers = offers ?? [Self.offeredChapterID: Self.offer]
        self.pictures = pictures
        self.now = now
    }

    // MARK: For tests and previews

    /// Another person changes something, or an end comes from outside.
    public func change(_ id: FriendChapter.ID, _ body: (inout FriendChapter) -> Void) {
        if let index = chapters.firstIndex(where: { $0.id == id }) { body(&chapters[index]) }
    }

    public func end(_ id: FriendChapter.ID) { chapters.removeAll { $0.id == id } }

    // MARK: ChapterFriends

    public func refresh() async throws {
        try check(direct: true)
        chapters.removeAll { $0.state == .stopping }
        for index in chapters.indices {
            chapters[index].photos.removeAll { $0.delivery == .notRemovedYet }
            chapters[index].words.removeAll { $0.delivery == .notRemovedYet }
            for photo in chapters[index].photos.indices { chapters[index].photos[photo].delivery = .confirmed }
            for words in chapters[index].words.indices { chapters[index].words[words].delivery = .confirmed }
            chapters[index].state = .upToDate
        }
    }

    public func picture(of photoID: String, in id: FriendChapter.ID) async -> Data? {
        chapters.first { $0.id == id }?.photos.contains { $0.id == photoID } == true ? pictures(photoID) : nil
    }

    public func offer(chapterID: String) async throws -> ChapterOffer {
        try check()
        guard let offer = offers[chapterID] else { throw ChapterFriendsError.failed }
        return offer
    }

    public func share(
        chapterID: String, name: String, photoIDs: [String], chapterWordIDs: [String]
    ) async throws -> (id: FriendChapter.ID, outcome: ChapterOutcome) {
        try check()
        guard !chapters.contains(where: { $0.role == .owner(chapterID: chapterID) && $0.state != .stopping }) else { throw ChapterFriendsError.alreadyShared }
        let id = number("moments-chapter-made-up")
        let me = FriendChapter.Person(id: "me", name: "Mia", isMe: true, isOwner: true)
        let words: [FriendChapter.Words] = (offers[chapterID]?.chapterWords ?? []).filter { chapterWordIDs.contains($0.id) }.map {
            FriendChapter.Words(id: $0.id, photoID: nil, authorID: me.id, text: $0.text, writtenAt: now(), canEdit: true, canDelete: true, delivery: sent)
        }
        chapters.append(FriendChapter(
            id: id, role: .owner(chapterID: chapterID), name: name, state: isOffline ? .offline(since: now()) : .upToDate,
            people: [me], photos: photoIDs.map(newPhoto), words: words
        ))
        return (id, outcome)
    }

    public func add(photoIDs: [String], to id: FriendChapter.ID) async throws -> ChapterOutcome {
        let index = try own(id)
        chapters[index].notAdded.subtract(photoIDs)
        let there = Set(chapters[index].photos.compactMap(\.libraryID))
        chapters[index].photos += photoIDs.filter { !there.contains($0) }.map(newPhoto)
        return outcome
    }

    public func takeOut(photoIDs: [String], from id: FriendChapter.ID) async throws -> ChapterOutcome {
        let index = try own(id)
        for photo in chapters[index].photos.indices where photoIDs.contains(chapters[index].photos[photo].id) {
            chapters[index].photos[photo].delivery = .notRemovedYet
        }
        if !isOffline {
            chapters[index].photos.removeAll { photoIDs.contains($0.id) }
            chapters[index].words.removeAll { $0.photoID.map(photoIDs.contains) ?? false }
        }
        return outcome
    }

    public func rename(_ id: FriendChapter.ID, to name: String) async throws -> ChapterOutcome {
        let index = try own(id)
        chapters[index].name = name
        return outcome
    }

    public func invite(to id: FriendChapter.ID) async throws -> URL {
        let index = try own(id, direct: true)
        let person = number("invited")
        chapters[index].people.append(FriendChapter.Person(id: person, name: nil, hasJoined: false))
        return URL(string: "https://example.com/\(person)")!
    }

    public func remove(personID: String, from id: FriendChapter.ID) async throws {
        let index = try own(id, direct: true)
        guard chapters[index].people.contains(where: { $0.id == personID && !$0.isOwner }) else { throw ChapterFriendsError.notAllowed }
        chapters[index].people.removeAll { $0.id == personID }
    }

    public func stop(_ id: FriendChapter.ID) async throws -> ChapterOutcome {
        let index = try own(id)
        if isOffline { chapters[index].state = .stopping } else { chapters.remove(at: index) }
        return outcome
    }

    public func preview(of link: URL) async throws -> ChapterInvitation {
        try check(direct: true)
        guard link.host() == "example.com" else { throw ChapterFriendsError.invalidLink }
        return invitation
    }

    public func join(_ link: URL) async throws -> FriendChapter.ID {
        try check(direct: true)
        guard link.host() == "example.com" else { throw ChapterFriendsError.invalidLink }
        if !chapters.contains(where: { $0.id == Self.fromAFriend.id }) { chapters.append(Self.fromAFriend) }
        return Self.fromAFriend.id
    }

    public func leave(_ id: FriendChapter.ID) async throws {
        let index = try find(id, direct: true)
        guard chapters[index].role == .guest else { throw ChapterFriendsError.notAllowed }
        chapters.remove(at: index)
    }

    public func write(_ text: String, on photoID: String?, in id: FriendChapter.ID) async throws -> ChapterOutcome {
        let index = try find(id)
        if let photoID, !chapters[index].photos.contains(where: { $0.id == photoID }) { throw ChapterFriendsError.gone }
        let me = chapters[index].people.first(where: \.isMe)?.id ?? "me"
        chapters[index].words.append(FriendChapter.Words(
            id: number("words"), photoID: photoID, authorID: me, text: text, writtenAt: now(), canEdit: true, canDelete: true, delivery: sent
        ))
        return outcome
    }

    public func edit(wordsID: String, to text: String, in id: FriendChapter.ID) async throws -> ChapterOutcome {
        let index = try find(id)
        guard let words = chapters[index].words.firstIndex(where: { $0.id == wordsID }) else { throw ChapterFriendsError.gone }
        guard chapters[index].words[words].canEdit else { throw ChapterFriendsError.notAllowed }
        chapters[index].words[words].text = text
        chapters[index].words[words].changedAt = now()
        chapters[index].words[words].delivery = sent
        return outcome
    }

    public func delete(wordsID: String, in id: FriendChapter.ID) async throws -> ChapterOutcome {
        let index = try find(id)
        guard let words = chapters[index].words.firstIndex(where: { $0.id == wordsID && $0.canDelete }) else { throw ChapterFriendsError.notAllowed }
        if isOffline { chapters[index].words[words].delivery = .notRemovedYet } else { chapters[index].words.remove(at: words) }
        return outcome
    }

    // MARK: Helpers

    private var outcome: ChapterOutcome { isOffline ? .waiting : .done }
    private var sent: FriendChapter.Delivery { isOffline ? .notSentYet : .confirmed }

    private func number(_ prefix: String) -> String {
        lastNumber += 1
        return "\(prefix)-\(lastNumber)"
    }

    private func newPhoto(_ libraryID: String) -> FriendChapter.Photo {
        FriendChapter.Photo(id: number("photo"), libraryID: libraryID, takenAt: now(), delivery: sent)
    }

    private func check(direct: Bool = false) throws {
        guard isEnabled else { throw ChapterFriendsError.off }
        if let error = nextError {
            nextError = nil
            throw error
        }
        if direct, isOffline { throw ChapterFriendsError.offline }
    }

    private func find(_ id: FriendChapter.ID, direct: Bool = false) throws -> Int {
        try check(direct: direct)
        guard let index = chapters.firstIndex(where: { $0.id == id }) else { throw ChapterFriendsError.ended }
        return index
    }

    private func own(_ id: FriendChapter.ID, direct: Bool = false) throws -> Int {
        let index = try find(id, direct: direct)
        guard case .owner = chapters[index].role else { throw ChapterFriendsError.notAllowed }
        return index
    }

    // MARK: Made-up chapters

    public static let offeredChapterID = "made-up-lake"

    static let offer = ChapterOffer(
        name: "A day at the lake", photoIDs: ["lake-1", "lake-2", "lake-3"],
        photoWords: ["lake-1": [ChapterOffer.Text(id: "lake-1-words", text: "Nobody wanted to go first.")]],
        chapterWords: [ChapterOffer.Text(id: "lake-words", text: "The water was still cold.")],
        leftOut: [.othersPhotos: 2, .othersWords: 1, .aiTexts: 1]
    )

    private static func day(_ hour: Double) -> Date { Date(timeIntervalSince1970: 1_780_000_000 + hour * 3600) }

    public static let mine = FriendChapter(
        id: "moments-chapter-made-up-mine", role: .owner(chapterID: "made-up-hike"), name: "Weekend hike", state: .upToDate,
        people: [
            FriendChapter.Person(id: "me", name: "Mia", isMe: true, isOwner: true),
            FriendChapter.Person(id: "ben", name: "Ben"),
            FriendChapter.Person(id: "open", name: nil, hasJoined: false)
        ],
        photos: (1...5).map {
            FriendChapter.Photo(id: "hike-\($0)", libraryID: "made-up-hike-\($0)", takenAt: day(Double($0)), timeZoneOffset: 60, latitude: 0.01 * Double($0), longitude: 0.02)
        },
        words: [
            FriendChapter.Words(id: "hike-a", photoID: "hike-1", authorID: "me", text: "We left far too early.", writtenAt: day(6), canEdit: true, canDelete: true),
            FriendChapter.Words(id: "hike-b", photoID: "hike-1", authorID: "ben", text: "Worth it for the sunrise!", writtenAt: day(7), canEdit: false, canDelete: true),
            FriendChapter.Words(id: "hike-c", photoID: nil, authorID: "ben", text: "Again next year?", writtenAt: day(8), canEdit: false, canDelete: true)
        ]
    )

    public static let fromAFriend = FriendChapter(
        id: "moments-chapter-made-up-friend", role: .guest, name: "Ben's birthday", state: .upToDate,
        people: [
            FriendChapter.Person(id: "ben", name: "Ben", isOwner: true),
            FriendChapter.Person(id: "me", name: "Mia", isMe: true),
            FriendChapter.Person(id: "unnamed", name: nil)
        ],
        photos: (1...4).map { FriendChapter.Photo(id: "cake-\($0)", takenAt: day(30 + Double($0)), timeZoneOffset: 60, latitude: 0.03, longitude: 0.01 * Double($0)) },
        words: [
            FriendChapter.Words(id: "cake-a", photoID: "cake-1", authorID: "ben", text: "Three candles, for simplicity.", writtenAt: day(35), canEdit: false, canDelete: false),
            FriendChapter.Words(id: "cake-b", photoID: "cake-1", authorID: "me", text: "The cake was gone in minutes.", writtenAt: day(36), canEdit: true, canDelete: true)
        ]
    )
}
