// high-risk: sharing: what a record in a guest's zone can hold
import Foundation

// Sharing with a person beyond today's partner ("guest"): a zone of their
// own in iCloud, and on the device a store of its own (``GuestStore``).
//
// Nothing here converts to or from ``SyncRecord``, on purpose: a guest's
// things never enter the library, so no page, AI request, export or the
// partner's zone can meet them. The only way out of the library is
// ``Projection``. Nothing in the apps calls this yet.

/// A record's name in a guest's zone.
public struct GuestName: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public enum Side: String, Sendable, Codable {
        /// Projected from the owner's own zone (``Projection``).
        case owner = "a"
        /// Made in the guest's zone, by the owner or the guest.
        case made = "c"
    }

    public let side: Side
    public let id: String

    public init(_ side: Side, _ id: String) {
        self.side = side
        self.id = id
    }

    public var description: String { side.rawValue + "-" + id }

    public static func < (lhs: GuestName, rhs: GuestName) -> Bool { lhs.description < rhs.description }
}

/// What a record says. A new field has to be added here by name before it can
/// reach a guest; there is no list of loose fields.
public enum GuestContent: Equatable, Sendable, Codable {
    case chapter(name: String, start: Date?, end: Date?)
    case place(name: String, kind: String?, latitude: Double?, longitude: Double?, parent: GuestName?)
    case photo(GuestPhoto)
    /// The photo has a picture. The file goes beside the record.
    case picture(photo: GuestName)
    case words(photo: GuestName, text: String, writtenAt: Date?)
    case reply(words: GuestName, parent: GuestName?, text: String, writtenAt: Date?)
    case heart(photo: GuestName, at: Date?)
    case voice(photo: GuestName, GuestVoice)

    /// What it hangs on: without these it makes no sense in the zone.
    public var rests: [GuestName] {
        switch self {
        case .chapter: return []
        case .place(_, _, _, _, let parent): return [parent].compactMap { $0 }
        case .photo(let photo): return [photo.chapter, photo.place].compactMap { $0 }
        case .picture(let photo), .words(let photo, _, _), .heart(let photo, _), .voice(let photo, _): return [photo]
        case .reply(let words, let parent, _, _): return [words, parent].compactMap { $0 }
        }
    }

    /// Parents go up first and are taken out last.
    var rank: Int {
        switch self {
        case .chapter, .place: return 0
        case .photo: return 1
        case .picture, .words, .heart, .voice: return 2
        case .reply: return 3
        }
    }
}

public struct GuestPhoto: Equatable, Sendable, Codable {
    public var chapter: GuestName
    public var place: GuestName?
    public var kind: String?
    public var takenAt: Date?
    public var dayKey: String?
    public var timeZone: String?
    public var latitude: Double?
    public var longitude: Double?
    public var width: Int?
    public var height: Int?
    public var duration: Double?

    public init(chapter: GuestName, takenAt: Date? = nil) {
        self.chapter = chapter
        self.takenAt = takenAt
    }
}

public struct GuestVoice: Equatable, Sendable, Codable {
    public var audio: SyncAssetRef
    public var seconds: Double?
    public var waveform: Data?
    public var transcript: String?
    public var locale: String?
    public var recordedAt: Date?
}

public struct GuestRecord: Equatable, Sendable, Codable {
    public let name: GuestName
    public let content: GuestContent
    /// Who made it and when they last changed it. Nil for the owner's
    /// projected records: they are always the owner's.
    public let made: Made?

    public struct Made: Equatable, Sendable, Codable {
        public let by: String
        public let at: Date

        public init(by: String, at: Date) {
            self.by = by
            self.at = SyncRecord.normalizedDate(at)
        }
    }

    public init(name: GuestName, content: GuestContent, made: Made?) {
        self.name = name
        self.content = content
        self.made = made
    }
}

/// Turns the ID of one of the owner's records into its name in one guest's
/// zone and back. An ID can hold a file's checksum or a place's name, so the
/// app encrypts it with a key only the own zone has.
public struct GuestNaming: Sendable {
    public let seal: @Sendable (SyncRecordKey) -> String
    public let open: @Sendable (String) -> SyncRecordKey?

    public init(
        seal: @escaping @Sendable (SyncRecordKey) -> String,
        open: @escaping @Sendable (String) -> SyncRecordKey?
    ) {
        self.seal = seal
        self.open = open
    }

    func name(_ key: SyncRecordKey) -> GuestName { GuestName(.owner, seal(key)) }

    func key(_ name: GuestName) -> SyncRecordKey? { name.side == .owner ? open(name.id) : nil }
}
