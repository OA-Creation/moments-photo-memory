// high-risk: sharing: which chapters with friends a page lists, and what it may say of them
import Foundation

/// One chapter with friends as the Chapters page lists it. The names are to
/// show, never to store, log or send on.
public struct FriendShelfCard: Equatable, Sendable, Identifiable {
    public struct Person: Equatable, Sendable {
        /// Nil if iCloud doesn't say.
        public let name: String?
        public let isMe: Bool

        public init(name: String?, isMe: Bool) {
            self.name = name
            self.isMe = isMe
        }
    }

    public let zone: FriendChapterZone
    public let title: String
    /// Also those this app can't show: they are in the chapter.
    public let photos: Int
    public let cover: FriendPhotoID?
    /// Whoever is in: the starter first, me last.
    public let people: [Person]
    public let isMine: Bool
    public let someoneAsks: Bool

    public var id: FriendChapterZone { zone }

    public init(
        zone: FriendChapterZone, title: String, photos: Int, cover: FriendPhotoID?, people: [Person], isMine: Bool, someoneAsks: Bool
    ) {
        self.zone = zone
        self.title = title
        self.photos = photos
        self.cover = cover
        self.people = people
        self.isMine = isMine
        self.someoneAsks = someoneAsks
    }
}

/// Who is in a chapter's share, as iCloud tells this person now.
public struct FriendShelfShare: Sendable {
    /// To find the reminder of the request again. Never stored.
    public let link: FriendChapterLink?
    public let starter: String?
    /// Everybody else who is in, without me.
    public let others: [String?]
    public let someoneAsks: Bool

    public init(link: FriendChapterLink?, starter: String?, others: [String?], someoneAsks: Bool) {
        self.link = link
        self.starter = starter
        self.others = others
        self.someoneAsks = someoneAsks
    }
}

/// iCloud, or a test server, for the list of chapters.
@MainActor
public protocol FriendShelfCloud {
    associatedtype Source: FriendChapterSource
    func account() async throws -> String
    /// Every friend chapter this account started or is in.
    func zones(account: String) async throws -> [FriendChapterZone]
    func share(of zone: FriendChapterZone) async throws -> FriendShelfShare
    func source(of zone: FriendChapterZone) -> Source
}

public struct FriendShelfRead: Equatable, Sendable {
    public var cards: [FriendShelfCard]
    /// If false, chapters, photos or people may be missing. Never call the
    /// list empty then.
    public var isWhole: Bool

    public init(cards: [FriendShelfCard], isWhole: Bool) {
        self.cards = cards
        self.isWhole = isWhole
    }
}

/// Reads the list of chapters. Changes nothing in iCloud.
@MainActor
public struct FriendShelf<Cloud: FriendShelfCloud> {
    public let account: String
    private let cloud: Cloud
    private let notes: FriendRequestNotes

    /// - Parameter account: the verified account that `notes` was opened for.
    public init(account: String, notes: FriendRequestNotes, cloud: Cloud) {
        self.account = account
        self.notes = notes
        self.cloud = cloud
    }

    /// Throws only if nothing at all can be said. A chapter that can't be
    /// read keeps its card from `before`, if it had one.
    public func read(before: [FriendShelfCard] = []) async throws -> FriendShelfRead {
        try await checkAccount()
        let zones = try await cloud.zones(account: account)
        var read = FriendShelfRead(cards: [], isWhole: true)
        var latest: [FriendChapterZone: String] = [:]
        for zone in zones {
            do {
                let share = try await cloud.share(of: zone)
                let whole = try await FriendChapterReader(zone: zone, account: account, source: cloud.source(of: zone)).read()
                let reading = whole.reading
                if reading.unavailable.contains(where: { $0.reason == .notRead }) { read.isWhole = false }
                // In: the reminder of the request has done its work.
                if let link = share.link { try? notes.forget(link) }
                guard let title = reading.title else { read.isWhole = false; keep(zone); continue }
                let hidden = reading.unavailable.filter { if case .photo = $0.kind { true } else { false } }.count
                let isMine = zone.database == .privateDatabase
                let me = FriendShelfCard.Person(name: nil, isMe: true)
                let others = share.others.map { FriendShelfCard.Person(name: $0, isMe: false) }
                read.cards.append(FriendShelfCard(
                    zone: zone, title: title, photos: reading.photos.count + hidden, cover: reading.photos.first?.id,
                    people: isMine ? others + [me] : [.init(name: share.starter, isMe: false)] + others + [me],
                    isMine: isMine, someoneAsks: isMine && share.someoneAsks
                ))
                latest[zone] = reading.photos.compactMap(\.id.time.day).max()
            } catch {
                try Task.checkCancellation()
                if error as? FriendReadFailure == .wrongAccount || error as? FriendSendTrouble == .wrongAccount { throw error }
                read.isWhole = false
                keep(zone)
            }
        }
        try await checkAccount()
        // As the own chapters: the latest days first.
        read.cards.sort { a, b in
            let (x, y) = (latest[a.zone] ?? "", latest[b.zone] ?? "")
            return x == y ? a.zone.zoneName < b.zone.zoneName : x > y
        }
        return read

        func keep(_ zone: FriendChapterZone) {
            if let card = before.first(where: { $0.zone == zone }) { read.cards.append(card) }
        }
    }

    private func checkAccount() async throws {
        guard notes.isOpen, try await cloud.account() == account, notes.isOpen else { throw FriendReadFailure.wrongAccount }
    }
}
