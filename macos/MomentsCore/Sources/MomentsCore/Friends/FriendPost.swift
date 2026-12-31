// high-risk: sharing: what one person adds to a chapter shared with friends, and what became of it
import Foundation

/// What the person chose to add in one go. All of it lands, or nothing.
public struct FriendPost: Equatable, Sendable {
    public struct Words: Equatable, Sendable {
        public enum Target: Equatable, Sendable {
            case newInChapter
            case newUnder(FriendPhotoID)
            /// Replaces the text of one's own entry, by its record name.
            case edit(String)
        }

        /// The piece of writing in `MyWriting`.
        public var writingID: String
        public var text: String
        public var target: Target
        /// From the library, with a `FriendStep`.
        public var isBrought: Bool
        /// Of this one attempt.
        public var submissionID: String

        public init(
            writingID: String, text: String, target: Target, isBrought: Bool = false, submissionID: String? = nil
        ) {
            self.writingID = writingID
            self.text = text
            self.target = target
            self.isBrought = isBrought
            self.submissionID = submissionID ?? FriendRecordName.newRandom()
        }
    }

    public struct Photo: Equatable, Sendable {
        public var id: FriendPhotoID
        public var picture: SyncAssetRef

        public init(id: FriendPhotoID, picture: SyncAssetRef) {
            self.id = id
            self.picture = picture
        }
    }

    public var photos: [Photo]
    public var words: [Words]

    public init(photos: [Photo] = [], words: [Words] = []) {
        self.photos = photos
        self.words = words
    }
}

/// How many photos may go out in one post.
public struct FriendPostLimit: Equatable, Sendable {
    public let photos: Int
    public let bytes: Int

    /// The most that was ever sent in one go: 60 pictures, 35 MB, in 330 s,
    /// from a Mac on a home network (12-30). NOT measured on an iPhone, nor
    /// with one that gets locked meanwhile.
    public static let measured = FriendPostLimit(photos: 60, bytes: 35_000_000)

    public func allows(_ pictures: [SyncAssetRef]) -> Bool {
        pictures.count <= photos && pictures.reduce(0) { $0 + $1.byteCount } <= bytes
    }
}

/// Why a post was not sent. Nothing left the device.
public enum FriendNotSent: Error, Equatable, Sendable {
    /// This person's stay isn't open for posts, or the chapter was read by
    /// somebody else.
    case notOpen
    case empty
    /// More than one request can hold, or more than `FriendPostLimit.measured`.
    /// Send less at a time.
    case tooMany
    /// The photo was taken out; new words can't go under it.
    case photoGone
    /// The entry to change isn't there any more, wasn't read, or is somebody
    /// else's.
    case entryGone
    /// The photos were named for another stay.
    case oldPhotoNames
    /// A photo stands in it twice, or is in the chapter already; or the same
    /// words would stand twice at one place.
    case sameTwice
    /// An edit goes alone: found in the chapter, its text says nothing about
    /// anything sent with it.
    case editNotAlone
    case wrongAccount
    /// A ticked text isn't in the offer, or has no place: its photo doesn't go
    /// along, and the person chose no other. Or a photo isn't this person's own.
    case notOffered
    /// A ticked text stands in the chapter already. Show the words anew.
    case alreadyThere
    /// A ticked text may stand there already, and only the person can say.
    case mayBeThere
    /// One of this person's texts in the chapter couldn't be read just now, so
    /// nobody can tell what stands there already. Read again.
    case unread
    /// The offer isn't the same any more, or couldn't be checked. Show the
    /// words anew.
    case wordsChanged
}

/// One record of a request. Nothing else may be made of it: with
/// `systemFields` it changes exactly that version, without it is new.
public struct FriendSave: Equatable, Sendable {
    public var type: String
    public var name: String
    public var systemFields: Data?
    public var fields: [String: SyncValue]
}

/// What iCloud says about one record that it didn't save, or why nothing was
/// heard.
public enum FriendSendTrouble: Error, Equatable, Sendable {
    /// The version it quotes isn't the newest any more.
    case conflict
    /// The record to change isn't there.
    case gone
    /// Refused only because another one in the request was.
    case together
    /// Stopped, or this person isn't in it (any more).
    case noAccess
    /// The iCloud storage of whoever started the chapter.
    case storageFull
    case tooLarge
    /// Offline or busy.
    case wait(seconds: TimeInterval)
    /// Also when iCloud only wants the sign-in confirmed.
    case wrongAccount
    /// Called off on the way.
    case stopped
    /// This device's own files can't be read or written now, for example
    /// because the iPhone is locked.
    case ownFiles
    /// A text for logs, from `FriendErrorLog`.
    case other(String)

    /// What an error says once something may have been sent. Nil if it is no
    /// longer anybody's: the account, the action or the reader is another one.
    init?(_ error: any Error) {
        switch error {
        case let error as FriendSendTrouble: self = error
        case let error as FriendJournal.Trouble:
            if error == .closed || error == .changed { return nil }
            self = .ownFiles
        case let error as FriendReadFailure:
            switch error {
            case .notThere: self = .noAccess
            case .wait(let seconds): self = .wait(seconds: seconds)
            case .wrongAccount: self = .wrongAccount
            case .outdated: return nil
            case .other(let text): self = .other(text)
            case .tokenExpired, .stuck, .nothingThere: self = .other("read \(error)")
            }
        case is CancellationError: self = .stopped
        case is MyWriting.Trouble: self = .ownFiles
        default: self = .other(FriendErrorLog.text(for: error))
        }
    }

    /// The one that tells a person most.
    static func telling(_ troubles: [FriendSendTrouble]) -> FriendSendTrouble? {
        func rank(_ trouble: FriendSendTrouble) -> Int {
            switch trouble {
            case .storageFull: 0
            case .tooLarge: 1
            case .noAccess: 2
            case .wrongAccount: 3
            case .conflict: 4
            case .gone: 5
            case .wait: 6
            case .ownFiles: 7
            case .stopped: 8
            case .other: 9
            case .together: 10
            }
        }
        return troubles.min { rank($0) < rank($1) }
    }
}

/// iCloud's answer to a request. A request can end without an error although
/// every record in it was refused, so only the records count.
public struct FriendAnswer: Equatable, Sendable {
    public enum Record: Equatable, Sendable {
        /// Saved, or deleted, as asked.
        case saved
        case refused(FriendSendTrouble)
    }

    /// By name. One without an answer is missing: not a yes and not a no.
    public var records: [String: Record]
    public var whole: FriendSendTrouble?

    public init(records: [String: Record], whole: FriendSendTrouble?) {
        self.records = records
        self.whole = whole
    }

    public func saved(all names: [String]) -> Bool { !names.isEmpty && names.allSatisfy { records[$0] == .saved } }

    public var trouble: FriendSendTrouble? {
        let refused = records.values.compactMap { record -> FriendSendTrouble? in
            if case .refused(let trouble) = record { return trouble }
            return nil
        }
        return .telling(refused + [whole].compactMap { $0 })
    }
}

/// Where a request goes: iCloud, or a test server.
@MainActor
public protocol FriendChapterSink {
    associatedtype Request

    /// Makes the whole request before anything is noted or sent. Throws if a
    /// picture is missing or an old version can't be understood; it never
    /// makes a new record instead. `names` are deleted in it, whatever their
    /// version is by then.
    func request(_ saves: [FriendSave], deleting names: [String]) throws -> Request

    /// Sends it once, all or nothing, each record only over the version it
    /// quotes.
    func send(_ request: Request) async -> FriendAnswer
}

extension FriendChapterSink {
    func request(_ saves: [FriendSave]) throws -> Request { try request(saves, deleting: []) }
}

/// What became of a post.
public enum FriendPostOutcome: Equatable, Sendable {
    /// It is in the chapter. `notThereNow` are records that were taken out
    /// since, or don't stand there as they were sent any more.
    case added(notThereNow: Set<String>)
    /// It isn't in the chapter now and can't appear later. `wasNever`: it
    /// never was. If false, that isn't known; don't say that nobody saw it.
    case notThere(wasNever: Bool, why: FriendSendTrouble?)
    /// It may be there. `mayStillAppear` later, too. The note stays in the
    /// journal for `finish`.
    case notKnown(mayStillAppear: Bool, why: FriendSendTrouble?)
    /// The account changed meanwhile, or somebody else ended it. Say nothing.
    case outdated

    /// Then the person gets one plain message, and nothing else is done.
    public var isStorageFull: Bool {
        switch self {
        case .notThere(_, let why), .notKnown(_, let why): why == .storageFull
        case .added, .outdated: false
        }
    }
}
