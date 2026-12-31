// high-risk: sharing: decides which records of a friend chapter are genuine
import Foundation

/// One record of a friend chapter as iCloud gave it. Creator and modifier are
/// iCloud's own, never a field.
public struct FriendStoredRecord: Equatable, Sendable {
    public var type: String
    public var name: String
    public var creator: String?
    public var modifier: String?
    public var created: Date?
    public var fields: [String: SyncValue]
    /// False if iCloud named the record but it, or its picture, couldn't be
    /// had this time. What is known of it besides the name may be nothing.
    public var isRead: Bool

    public init(
        type: String, name: String, creator: String?, modifier: String?, created: Date?, fields: [String: SyncValue],
        isRead: Bool = true
    ) {
        self.type = type
        self.name = name
        self.creator = creator
        self.modifier = modifier
        self.created = created
        self.fields = fields
        self.isRead = isRead
    }
}

/// What a complete read of a friend chapter says. A record that can't be
/// trusted or understood is listed as unavailable, never dropped: a missing
/// record would mean that somebody took it out.
public struct FriendChapterReading: Equatable, Sendable {
    public struct Photo: Equatable, Sendable {
        public let id: FriendPhotoID
        public let writer: String
        /// Nil if this read didn't ask for the picture.
        public let picture: SyncAssetRef?
    }

    public struct Entry: Equatable, Sendable {
        public enum Place: Equatable, Sendable {
            case chapter
            case photo(FriendPhotoID)
            /// Written under a photo, but which one can't be read.
            case unreadablePhoto
        }

        public let name: String
        public let writer: String
        public let text: String
        public let place: Place
        public let created: Date
    }

    public struct Unavailable: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case heading, writer, photo(FriendPhotoID?), entry, unknown }
        public enum Reason: Equatable, Sendable {
            case damaged, newerVersion, unknownAuthor
            /// It is there, but couldn't be had this time. Another read may.
            case notRead
            /// Last changed by somebody who may not.
            case altered
        }

        public let name: String
        public let kind: Kind
        public let reason: Reason
        public let creator: String?
    }

    public enum PhotoState: Equatable, Sendable { case live, removed, unavailable }

    /// The account that did the read, and the zone's owner. Pass on these,
    /// not what CloudKit said: it may name either by a placeholder.
    public let me: String
    public let starter: String
    public private(set) var title: String?
    /// By account. Without one, nobody can post; it doesn't mean they left.
    public private(set) var writers: [String: FriendWriting] = [:]
    /// In the order of the chapter.
    public private(set) var photos: [Photo] = []
    /// Oldest first.
    public private(set) var entries: [Entry] = []
    public private(set) var unavailable: [Unavailable] = []

    /// - Parameters:
    ///   - me: the verified account that did the read.
    ///   - starter: the owner of the zone.
    ///   - others: everybody else in the share whose account is known.
    ///   - withPictures: the read asked for the pictures, so one without is damaged.
    public init(
        records: [FriendStoredRecord], zoneName: String, me: String, starter: String,
        others: Set<String> = [], withPictures: Bool = false
    ) {
        func account(_ raw: String?) -> String? {
            guard let raw, !raw.isEmpty else { return nil }
            return raw == FriendWriting.currentUser ? me : raw
        }
        let starter = account(starter) ?? starter
        self.me = me
        self.starter = starter
        let seen = records.flatMap { [account($0.creator), account($0.modifier)] }.compactMap { $0 }
        let known = Set(seen + others.compactMap(account) + [me, starter])
        let accountByRecord = Dictionary(
            known.map { (FriendRecordName.writer(account: $0, zoneName: zoneName), $0) }, uniquingKeysWith: { a, _ in a }
        )

        for record in records.sorted(by: { $0.name < $1.name }) where record.type != "cloudkit.share" {
            let creator = account(record.creator), modifier = account(record.modifier)
            func fail(_ kind: Unavailable.Kind, _ reason: Unavailable.Reason) {
                unavailable.append(Unavailable(name: record.name, kind: kind, reason: reason, creator: creator))
            }
            /// The record is its creator's own, and nobody else changed it.
            func owner(_ kind: Unavailable.Kind) -> String? {
                guard let creator, let modifier else { fail(kind, .unknownAuthor); return nil }
                guard creator == modifier else { fail(kind, .altered); return nil }
                return creator
            }
            guard record.isRead else { fail(Self.kind(of: record), .notRead); continue }

            // By its type too: a picture with an odd name is still a picture
            // that somebody put here.
            if record.type == "PreviewAsset" || FriendRecordName.split(record.name, kind: "photo") != nil {
                let id = FriendPhotoID(name: record.name)
                guard let writer = owner(.photo(id)) else { continue }
                guard let id, record.type == "PreviewAsset" else { fail(.photo(id), .damaged); continue }
                guard !id.isNewerVersion else { fail(.photo(id), .newerVersion); continue }
                var picture: SyncAssetRef?
                if case .asset(let asset) = record.fields["preview"] { picture = asset }
                if withPictures, picture == nil { fail(.photo(id), .damaged); continue }
                photos.append(Photo(id: id, writer: writer, picture: picture))
            } else if let (version, _) = FriendRecordName.split(record.name, kind: "writer") {
                guard version == 1 else { fail(.writer, .newerVersion); continue }
                guard let writer = accountByRecord[record.name], let creator, let modifier else {
                    fail(.writer, .unknownAuthor); continue
                }
                guard creator == starter, modifier == starter || modifier == writer else { fail(.writer, .altered); continue }
                guard record.type == "Trip", let text = record.fields["name"]?.stringValue else { fail(.writer, .damaged); continue }
                switch FriendWriting.read(text) {
                case .damaged: fail(.writer, .damaged)
                case .newerVersion: fail(.writer, .newerVersion)
                case .known(let writing):
                    // Only the starter removes, so only they can have written that.
                    let isRemoved = writing.state == .closing(.removed) || writing.state == .closed(.removed)
                    if isRemoved, modifier != starter { fail(.writer, .altered) } else { writers[writer] = writing }
                }
            } else if let (version, _) = FriendRecordName.split(record.name, kind: "entry") {
                guard version == 1 else { fail(.entry, .newerVersion); continue }
                guard let writer = owner(.entry) else { continue }
                guard record.type == "Memory", let created = record.created, let text = record.fields["text"]?.stringValue,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { fail(.entry, .damaged); continue }
                let place: Entry.Place
                if let field = record.fields["mediaID"] {
                    place = field.stringValue.flatMap(FriendPhotoID.init(name:)).map(Entry.Place.photo) ?? .unreadablePhoto
                } else {
                    place = .chapter
                }
                entries.append(Entry(name: record.name, writer: writer, text: text, place: place, created: created))
            } else if record.name == FriendRecordName.heading {
                guard let author = owner(.heading) else { continue }
                guard author == starter else { fail(.heading, .altered); continue }
                guard record.type == "Trip", let text = record.fields["name"]?.stringValue, !text.isEmpty else {
                    fail(.heading, .damaged); continue
                }
                title = text
            } else {
                fail(.unknown, .newerVersion)
            }
        }
        photos.sort { $0.id < $1.id }
        entries.sort { ($0.created, $0.name) < ($1.created, $1.name) }
    }

    /// What a record is, as far as its name and type tell.
    private static func kind(of record: FriendStoredRecord) -> Unavailable.Kind {
        if record.type == "PreviewAsset" || FriendRecordName.split(record.name, kind: "photo") != nil {
            return .photo(FriendPhotoID(name: record.name))
        }
        if FriendRecordName.split(record.name, kind: "writer") != nil { return .writer }
        if FriendRecordName.split(record.name, kind: "entry") != nil { return .entry }
        return record.name == FriendRecordName.heading ? .heading : .unknown
    }

    /// With this entry as iCloud confirmed it, new or in place of the one with
    /// its name, until the next read.
    func with(_ entry: Entry) -> FriendChapterReading {
        var next = self
        if let index = next.entries.firstIndex(where: { $0.name == entry.name }) {
            next.entries[index] = entry
        } else {
            next.entries.append(entry)
        }
        return next
    }

    /// With this person's new photo as iCloud confirmed it, until the next read.
    func with(photo id: FriendPhotoID) -> FriendChapterReading {
        guard state(of: id) == .removed else { return self }
        var next = self
        next.photos.append(Photo(id: id, writer: me, picture: nil))
        return next
    }

    /// Without photos and entries that are surely gone.
    func without(_ names: Set<String>) -> FriendChapterReading {
        var next = self
        next.photos.removeAll { names.contains($0.id.name) }
        next.entries.removeAll { names.contains($0.name) }
        next.unavailable.removeAll { names.contains($0.name) }
        return next
    }

    /// Of every photo and entry, and of what can't be shown.
    var names: Set<String> { Set(photos.map(\.id.name) + entries.map(\.name) + unavailable.map(\.name)) }

    /// Whether the photo that words stand under is still in the chapter.
    public func state(of id: FriendPhotoID) -> PhotoState {
        if photos.contains(where: { $0.id == id }) { return .live }
        return unavailable.contains { $0.name == id.name } ? .unavailable : .removed
    }

    /// The photos to take out when this stay ends: made by that account and
    /// added in that period, also those this app can't show. `unclear` ones
    /// may be among them, but their maker or their period can't be read:
    /// they are not to be deleted, and while there are any, nobody may be
    /// told that all are gone.
    public func photosToTakeOut(of account: String, period: String) -> (names: [String], unclear: [String]) {
        let account = account == FriendWriting.currentUser ? me : account
        var names = photos.filter { $0.writer == account && $0.id.period == period }.map(\.id.name)
        var unclear: [String] = []
        for record in unavailable {
            // Not read, and no name that says what it is: it may be a photo.
            if record.kind == .unknown, record.reason == .notRead { unclear.append(record.name) }
            guard case .photo(let id) = record.kind, id == nil || id?.period == period,
                  record.creator == account || record.creator == nil else { continue }
            if id != nil, record.creator != nil { names.append(record.name) } else { unclear.append(record.name) }
        }
        return (names, unclear)
    }
}
