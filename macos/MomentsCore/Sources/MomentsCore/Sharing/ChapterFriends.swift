// high-risk: sharing: what pages may show and do with a chapter shared with friends, and its switch
import Foundation
import Observation

/// Sharing one chapter with friends. Off until the pages are finished and two
/// accounts have tried it.
public enum ChapterFriendsFlag {
    public static let defaultsKey = "MomentsChapterFriends"
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: defaultsKey) }
}

/// One chapter shared with friends, as a page shows it. Everybody in it sees
/// everything in it. It is never part of the library: not in the timeline, the
/// map, people, search, backups, exports or anything sent to an AI.
public struct FriendChapter: Identifiable, Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        /// This person shares it; `chapterID` is the chapter in their library.
        case owner(chapterID: String)
        case guest
    }

    public enum State: Equatable, Sendable {
        /// Not read to its end yet: what is here may be a part.
        case loading
        case upToDate
        /// iCloud can't be reached; shown as it was at that time.
        case offline(since: Date)
        /// The owner is ending it, and iCloud has not confirmed yet: the
        /// others can still see it.
        case stopping
    }

    public struct Person: Identifiable, Equatable, Sendable {
        /// Opaque, only good for ``ChapterFriends`` calls. Never show it.
        public var id: String
        /// Nil when iCloud gives no name: the page needs words of its own.
        public var name: String?
        public var isMe: Bool
        public var isOwner: Bool
        /// False while an invitation is open.
        public var hasJoined: Bool

        public init(id: String, name: String?, isMe: Bool = false, isOwner: Bool = false, hasJoined: Bool = true) {
            self.id = id
            self.name = name
            self.isMe = isMe
            self.isOwner = isOwner
            self.hasJoined = hasJoined
        }
    }

    /// Whether what this device did has reached the others.
    public enum Delivery: Equatable, Sendable {
        case confirmed
        /// Being added or changed here; the others don't have it yet.
        case notSentYet
        /// Being taken out or deleted here; the others can still see it.
        case notRemovedYet
    }

    public struct Photo: Identifiable, Equatable, Sendable {
        /// The photo's ID in this shared chapter, another one in every chapter.
        public var id: String
        /// The photo in the owner's library, on the owner's devices only.
        public var libraryID: String?
        public var takenAt: Date?
        /// Minutes from GMT where it was taken, to show the time there.
        public var timeZoneOffset: Int?
        public var latitude: Double?
        public var longitude: Double?
        public var delivery: Delivery

        public init(
            id: String, libraryID: String? = nil, takenAt: Date? = nil, timeZoneOffset: Int? = nil,
            latitude: Double? = nil, longitude: Double? = nil, delivery: Delivery = .confirmed
        ) {
            self.id = id
            self.libraryID = libraryID
            self.takenAt = takenAt
            self.timeZoneOffset = timeZoneOffset
            self.latitude = latitude
            self.longitude = longitude
            self.delivery = delivery
        }
    }

    public struct Words: Identifiable, Equatable, Sendable {
        public var id: String
        /// Nil for words on the chapter as a whole.
        public var photoID: String?
        /// Who wrote them, as iCloud says. They may have left ``people``.
        public var authorID: String
        public var text: String
        public var writtenAt: Date
        public var changedAt: Date
        /// Only one's own words.
        public var canEdit: Bool
        /// One's own words, and for the owner everybody's.
        public var canDelete: Bool
        public var delivery: Delivery

        public init(
            id: String, photoID: String?, authorID: String, text: String, writtenAt: Date, changedAt: Date? = nil,
            canEdit: Bool, canDelete: Bool, delivery: Delivery = .confirmed
        ) {
            self.id = id
            self.photoID = photoID
            self.authorID = authorID
            self.text = text
            self.writtenAt = writtenAt
            self.changedAt = changedAt ?? writtenAt
            self.canEdit = canEdit
            self.canDelete = canDelete
            self.delivery = delivery
        }
    }

    /// The zone's name, `moments-chapter-<uuid>`.
    public var id: String
    public var role: Role
    public var name: String
    public var state: State
    public var people: [Person]
    /// Oldest first.
    public var photos: [Photo]
    /// Oldest first.
    public var words: [Words]
    /// Library IDs of the owner's photos that waited to be added here and were
    /// taken out on another device meanwhile, so they were not added. Each
    /// stays until it is added again or this device restarts.
    public var notAdded: Set<String> = []
    /// The library was read and the chapter is not in it, though nobody deleted
    /// it by hand on this device (merged, undone, or gone on another device).
    /// The others still see everything, and nothing new goes to them, until the
    /// owner stops the sharing or the chapter is back: ask.
    public var isMissingFromLibrary = false

    public init(id: String, role: Role, name: String, state: State, people: [Person], photos: [Photo], words: [Words]) {
        self.id = id
        self.role = role
        self.name = name
        self.state = state
        self.people = people
        self.photos = photos
        self.words = words
    }
}

/// What of a chapter in the library can be shared with friends, for the page
/// that asks. That page must say what stays out.
public struct ChapterOffer: Equatable, Sendable {
    public enum LeftOut: String, CaseIterable, Sendable {
        /// Photos the partner took, or a friend's daily photo saved here.
        case othersPhotos
        /// What the partner wrote.
        case othersWords
        /// Words of one's own to be opened together.
        case sealedWords
        /// Texts on the chapter that AI made, also if rewritten since.
        case aiTexts
        /// Words on a day or a place: nothing says for which chapter.
        case dayAndPlaceWords
    }

    public struct Text: Identifiable, Equatable, Sendable {
        public var id: String
        public var text: String
        public init(id: String, text: String) { self.id = id; self.text = text }
    }

    public var name: String
    /// One's own photos, by library ID, those shared already included. The
    /// words on a photo go with it.
    public var photoIDs: [String]
    /// The words that go with each photo, by library ID.
    public var photoWords: [String: [Text]]
    /// One's own words on the chapter as a whole.
    public var chapterWords: [Text]
    public var leftOut: [LeftOut: Int]

    public init(
        name: String, photoIDs: [String], photoWords: [String: [Text]] = [:], chapterWords: [Text], leftOut: [LeftOut: Int]
    ) {
        self.name = name
        self.photoIDs = photoIDs
        self.photoWords = photoWords
        self.chapterWords = chapterWords
        self.leftOut = leftOut
    }
}

/// What an invitation says before anyone joins. iCloud may give neither.
public struct ChapterInvitation: Equatable, Sendable {
    public var ownerName: String?
    public var chapterName: String?
    public init(ownerName: String?, chapterName: String?) { self.ownerName = ownerName; self.chapterName = chapterName }
}

public enum ChapterFriendsError: Error, Equatable, Sendable {
    /// The switch is off.
    case off
    /// iCloud can't be reached. Nothing was changed or kept for later.
    case offline
    /// Signed out of iCloud, or sharing isn't ready yet.
    case notReady
    case iCloudFull
    /// The chapter was ended, or this person was removed. It is gone from
    /// ``ChapterFriends/chapters`` too.
    case ended
    /// Not the owner's, not one's own words, or, for ``ChapterFriends/offer(chapterID:)``
    /// and ``ChapterFriends/share(chapterID:name:photoIDs:chapterWordIDs:)``, a
    /// chapter the partner shared.
    case notAllowed
    /// This chapter is already shared.
    case alreadyShared
    /// The words on these photos, or on the chapter, are no longer those of the
    /// last ``ChapterFriends/offer(chapterID:)``. Nothing was shared or added:
    /// ask for a new offer, show it, and let the person tap again.
    case changed
    /// Some of these photos were taken out on another device meanwhile and were
    /// not added; the rest were. ``FriendChapter/notAdded`` names them. A new
    /// offer still has them, because they are still in the library's chapter;
    /// adding them once more by hand works.
    case takenOut
    /// The photo written on, or the words edited, are no longer in the chapter.
    /// Nothing was sent; the page still has the text.
    case gone
    /// The link was used before or withdrawn.
    case invalidLink
    /// Something iCloud refused, or a file of this device that can't be read.
    case failed
}

/// What came of something that is kept on this device until it is sent.
public enum ChapterOutcome: Equatable, Sendable {
    /// iCloud confirmed it.
    case done
    /// Saved here and tried again by itself. Until then it has not happened
    /// for the others, and the page must say so.
    case waiting
}

/// Everything pages do with chapters shared with friends. The app has one;
/// previews and tests use ``InMemoryChapterFriends``.
///
/// Adding, taking out, writing and ending are kept on this device and come
/// back as ``ChapterOutcome``. Inviting, removing a person, joining and leaving
/// are not kept: they happen now or throw.
@MainActor
public protocol ChapterFriends: AnyObject, Observable {
    var isEnabled: Bool { get }
    /// Every shared chapter this device knows. One that ended is gone from here
    /// with everything in it, so an open page must close when its own is gone.
    var chapters: [FriendChapter] { get }

    /// Sends what waits and reads what is new; returns when both are over.
    func refresh() async throws
    /// The photo's small picture (JPEG or HEIC), or nil if it can't be had now.
    func picture(of photoID: String, in id: FriendChapter.ID) async -> Data?

    // The owner

    /// Also answers for a chapter that is shared already.
    func offer(chapterID: String) async throws -> ChapterOffer
    /// Shares exactly the photos and words the page showed, or throws
    /// ``ChapterFriendsError/changed``. Nobody sees them before someone is
    /// invited. Returns the shared chapter's ID.
    func share(chapterID: String, name: String, photoIDs: [String], chapterWordIDs: [String]) async throws -> (id: FriendChapter.ID, outcome: ChapterOutcome)
    /// `photoIDs` are library IDs. Throws ``ChapterFriendsError/changed`` or
    /// ``ChapterFriendsError/takenOut``.
    func add(photoIDs: [String], to id: FriendChapter.ID) async throws -> ChapterOutcome
    /// `photoIDs` are ``FriendChapter/Photo/id``.
    func takeOut(photoIDs: [String], from id: FriendChapter.ID) async throws -> ChapterOutcome
    func rename(_ id: FriendChapter.ID, to name: String) async throws -> ChapterOutcome
    /// A link that lets one person in, once.
    func invite(to id: FriendChapter.ID) async throws -> URL
    /// Returns once iCloud confirmed. Also withdraws an open invitation.
    func remove(personID: String, from id: FriendChapter.ID) async throws
    /// Ends it for everybody. Nothing changes in the library.
    func stop(_ id: FriendChapter.ID) async throws -> ChapterOutcome

    // The friend

    /// Joins nothing and keeps nothing. Throws as ``join(_:)`` does.
    func preview(of link: URL) async throws -> ChapterInvitation
    func join(_ link: URL) async throws -> FriendChapter.ID
    /// Leaves and clears this device. The person's words stay with the others.
    func leave(_ id: FriendChapter.ID) async throws

    // Words

    /// On a photo, or on the chapter if `photoID` is nil. The owner's become an
    /// ordinary memory in their library; a friend's are only in this chapter.
    func write(_ text: String, on photoID: String?, in id: FriendChapter.ID) async throws -> ChapterOutcome
    func edit(wordsID: String, to text: String, in id: FriendChapter.ID) async throws -> ChapterOutcome
    func delete(wordsID: String, in id: FriendChapter.ID) async throws -> ChapterOutcome
}
