// high-risk: which existing words may be offered for review in a friend chapter
import Foundation

/// Local review only. Neither the source IDs nor the omissions belong in the share.
public struct FriendChapterWords: Equatable, Sendable {
    /// MediaItem.id, PhotoNoteDay.key(for:), SyncModelCoding.isOwnPhoto(_:) and deletedAt != nil.
    /// Never read ownership from ownerAccountID alone: it is nil for most own photos, and for some old
    /// ones of the partner. nil here only means that the photo could not be read: then it is not safe.
    public struct Photo: Equatable, Sendable {
        public let id: String
        public let dayKey: String?
        public let isOwn: Bool?
        public let recentlyDeleted: Bool?

        public init(id: String, dayKey: String?, isOwn: Bool?, recentlyDeleted: Bool?) {
            self.id = id
            self.dayKey = dayKey
            self.isOwn = isOwn
            self.recentlyDeleted = recentlyDeleted
        }
    }

    /// Memory.mediaID; CollectionMemory.scopeRaw (trip/day), scopeKey and verbatim sourceNoteID;
    /// Comment.memoryID and parentCommentID (nil only for a direct comment).
    /// Keep TimeCapsule and private notes private. Never default an unknown scope to day.
    public enum Kind: Equatable, Sendable {
        case memory(String?), chapter(String, sourceNoteID: String?), day(String, sourceNoteID: String?)
        case comment(memoryID: String, parentID: String?)
        case privateText, unknown
    }

    /// Has this library only ever been used with the currently signed-in iCloud account?
    public enum AccountHistory: Equatable, Sendable { case yes, no, unknown }
    /// Per-record own-library read and pending writes, not a read receipt.
    public enum State: Sendable { case clear, pendingDeletion, unresolved, unread }
    /// Whose wording a text has: a photo memory, or a chapter or day text whose source names a note.
    /// Generated: PhotoNote.undoRecord lists the memory, and its text equals writtenText or that is nil.
    /// Personal needs proof: the memory's text equals PhotoNote.text (the words as typed) of this person's
    /// note on that photo, or this person has no note there. A missing record is none: an Undo clears it and it never reaches the
    /// person's other devices. Nor is a later updatedAt, or `kept:` in a source: an Undo that could
    /// not take a line back writes that over AI wording. Pass nil if in doubt.
    public enum Writing: Equatable, Sendable { case personal, generated }

    /// Copy id, text, createdAt and authorAccountID from Memory, CollectionMemory or Comment.
    public struct Candidate: Sendable {
        public let id: String?
        public let kind: Kind
        public var text: String?
        public var createdAt: Date?
        public var authorAccountID: String?
        /// Stored Memory.authorRaw only. Memory.author defaults unknown marks to .me.
        public var authorRaw: String?
        /// Current row, never MemoryRevision or another historical copy.
        public var isCurrent: Bool?
        /// Memory.isSealedUntilBothWritten, not its display mask; false for unsealable kinds.
        public var isSealed: Bool?
        public var state: State?
        /// nil is not offered where Writing asks for it; comments and texts typed in a chapter need none.
        public var writing: Writing?

        public init(id: String?, kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }

    public enum Reason: Equatable, Sendable {
        case differentLibraryAccount, unknownLibraryHistory
        case incomplete, ambiguousID, unknownKind, privateText, notOwn, earlierVersion, blank, sealed
        case pendingDeletion, unresolved, unread, generated, unsafeSource, otherChapter
        case photoNotChosen, notOwnPhoto, recentlyDeleted, dayNotChosen, context
    }

    public struct Omission: Equatable, Sendable {
        public let id: String?
        public let reason: Reason
    }

    public struct Word: Equatable, Sendable {
        public let id: String
        public let kind: Kind
        public let text: String
        public let createdAt: Date
        public let authorAccountID: String?

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.createdAt == rhs.createdAt
                && lhs.authorAccountID == rhs.authorAccountID && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    public struct Selection: Equatable, Sendable {
        public let photo: Photo
        public let words: [Word]
    }

    public let chapterID: String
    public let starterID: String
    /// Whether this library was only ever used with this account. If not, "own" says nothing about its
    /// photos either: tick none of them beforehand.
    public let isOwnLibrary: Bool
    public let photos: [Selection]
    public let chapter: [Word]
    public let omissions: [Omission]

    /// The same offer: what was left out, or in which order it was read, changes nothing in it.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chapterID == rhs.chapterID && lhs.starterID == rhs.starterID && lhs.isOwnLibrary == rhs.isOwnLibrary
            && lhs.photos == rhs.photos && lhs.chapter == rhs.chapter
    }

    /// Trip.id and the local author ID, not an iCloud identity. Pass nil, not [],
    /// if the strict library read did not finish and apply for this account and selection.
    /// `notePhotos`: PhotoNote.id to PhotoNote.mediaID, of the notes this library has.
    /// `isBringing`: the words are for a chapter that somebody already shares, by whoever brings them
    /// (`starterID` is their local author ID). Then words under the partner's photos count, too: that photo may
    /// stand there. The photo itself never goes along (``FriendStep``).
    public init?(chapterID: String, starterID: String, onlyCurrentAccount: AccountHistory,
                 photos: [Photo], notePhotos: [String: String], candidates: [Candidate]?, isBringing: Bool = false) {
        let source = SourceNotes.chapters([chapterID])
        guard let candidates, Self.present(starterID), Self.present(chapterID), source != SourceNotes.unknown else { return nil }
        self.chapterID = chapterID
        self.starterID = starterID
        isOwnLibrary = onlyCurrentAccount == .yes
        let chosen = Dictionary(grouping: photos, by: \.id)
        let usable = photos.filter {
            Self.present($0.id) && chosen[$0.id]?.count == 1 && ($0.isOwn == true || isBringing && $0.isOwn != nil) && $0.recentlyDeleted == false
        }
        let days = Set(usable.compactMap(\.dayKey))
        let usableIDs = Set(usable.map(\.id))
        let origins = Set(SourceNotes.ids(source)).union(notePhotos.filter { usableIDs.contains($0.value) }.keys)
        let counts = Dictionary(grouping: candidates.compactMap(\.id), by: { $0 }).mapValues(\.count)

        func wording(_ row: Candidate) -> Reason? {
            guard let writing = row.writing else { return .incomplete }
            return writing == .generated ? .generated : nil
        }

        // Where the words belong now: words of a chapter that became part of this one count as this one's.
        func collectionSource(_ origin: String, _ row: Candidate) -> Reason? {
            if SourceNotes.undoable(origin) != nil { return .generated }
            let names = SourceNotes.ids(origin)
            guard !names.isEmpty, names.allSatisfy(origins.contains) else { return .unsafeSource }
            // Beside this chapter only notes are left, and AI wrote from those.
            return Set(names).isSubset(of: SourceNotes.ids(source)) ? nil : wording(row)
        }

        func exclusion(_ row: Candidate) -> Reason? {
            guard onlyCurrentAccount == .yes else {
                return onlyCurrentAccount == .no ? .differentLibraryAccount : .unknownLibraryHistory
            }
            if row.kind == .privateText { return .privateText }
            if row.kind == .unknown { return .unknownKind }
            guard let id = row.id, Self.present(id), let text = row.text,
                  row.createdAt?.timeIntervalSince1970.isFinite == true,
                  let current = row.isCurrent, let sealed = row.isSealed else { return .incomplete }
            guard counts[id] == 1 else { return .ambiguousID }
            if row.authorAccountID != starterID {
                guard case .memory = row.kind, row.authorAccountID == nil, row.authorRaw == "me" else { return .notOwn }
            }
            guard current else { return .earlierVersion }
            guard !sealed else { return .sealed }
            guard Self.present(text) else { return .blank }
            switch row.state {
            case .pendingDeletion: return .pendingDeletion
            case .unresolved: return .unresolved
            case .unread, nil: return .unread
            case .clear: break
            }
            switch row.kind {
            case .memory(let photoID):
                guard let photoID, Self.present(photoID) else { return .incomplete }
                guard let selection = chosen[photoID], let photo = selection.first else { return .photoNotChosen }
                guard selection.count == 1 else { return .ambiguousID }
                guard let own = photo.isOwn, let deleted = photo.recentlyDeleted else { return .incomplete }
                guard own || isBringing else { return .notOwnPhoto }
                guard !deleted else { return .recentlyDeleted }
                return wording(row)
            case .chapter(let key, let origin):
                guard key == chapterID else { return .otherChapter }
                return origin.flatMap { collectionSource($0, row) } // typed about the chapter itself: no source
            case .day(let key, let origin):
                guard Self.present(key), days.contains(key) else { return .dayNotChosen }
                return origin.map { collectionSource($0, row) } ?? .unsafeSource
            case .comment: return nil
            case .privateText: return .privateText
            case .unknown: return .unknownKind
            }
        }

        let reasons = candidates.map(exclusion)
        var eligible: [String: Word] = [:]
        for (row, reason) in zip(candidates, reasons) where reason == nil {
            if let id = row.id, let text = row.text, let time = row.createdAt {
                eligible[id] = Word(id: id, kind: row.kind, text: text, createdAt: time, authorAccountID: row.authorAccountID)
            }
        }

        // Every ancestor must qualify independently, even if the app displays an orphan at the root.
        func contextPhoto(memoryID: String, parentID: String?) -> String? {
            guard let root = eligible[memoryID], case .memory(let photoID) = root.kind else { return nil }
            var seen = Set<String>()
            var next = parentID
            while let id = next {
                guard seen.insert(id).inserted, let parent = eligible[id],
                      case .comment(let link, let ancestor) = parent.kind, link == memoryID else { return nil }
                next = ancestor
            }
            return photoID
        }

        var omitted: [Omission] = []
        var byPhoto: [String: [Word]] = [:]
        var general: [Word] = []
        for (row, reason) in zip(candidates, reasons) {
            guard let id = row.id, let word = eligible[id] else {
                omitted.append(Omission(id: row.id, reason: reason ?? .incomplete))
                continue
            }
            switch word.kind {
            case .memory(let photoID?): byPhoto[photoID, default: []].append(word)
            case .comment(let memoryID, let parentID):
                if let photoID = contextPhoto(memoryID: memoryID, parentID: parentID) {
                    byPhoto[photoID, default: []].append(word)
                } else {
                    omitted.append(Omission(id: id, reason: .context))
                }
            case .chapter, .day: general.append(word)
            default: omitted.append(Omission(id: id, reason: .incomplete))
            }
        }
        func earlier(_ lhs: Word, _ rhs: Word) -> Bool { (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id) }
        self.photos = photos.map { Selection(photo: $0, words: (byPhoto[$0.id] ?? []).sorted(by: earlier)) }
        chapter = general.sorted(by: earlier)
        omissions = omitted
    }

    private static func present(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
