// high-risk: sharing: the picture and name a person chose, and who may receive them
import Foundation

/// The name, and if they like the small picture, a person chose for the
/// people they share with: the one exception to "face data stays with its
/// person" ("Chosen picture and name" in `docs/architecture.md`).
///
/// It travels as JSON in a `PreviewAsset` whose `mediaID` is ``mediaID``.
/// 1.2.0 passes over every record with that `mediaID`; any other preview it
/// does not know, a partner's Mac deletes.
public struct ChosenPerson: Equatable, Sendable {
    public static let mediaID = "film-partner-invite"
    static let type = "moments-chosen-person"
    static let version = 1
    public static let maxPixels = 256
    public static let maxPictureBytes = 100_000
    public static let maxPayloadBytes = 150_000

    /// The sender's account, as CloudKit knows it.
    public let account: String
    public let name: String
    /// A JPEG that holds the picture and nothing else.
    public let picture: Data?
    public let changedAtMilliseconds: Int64

    /// Nil when the name or the picture can't be sent. Draw the picture new,
    /// in sRGB and at most ``maxPixels`` wide and high: its color profile goes
    /// with the rest of its metadata.
    public init?(account: String, name: String, picture: Data?, changedAt: Date) {
        self.init(account: account, name: name, picture: picture,
                  milliseconds: Int64((changedAt.timeIntervalSince1970 * 1000).rounded()))
    }

    private init?(account: String, name: String, picture: Data?, milliseconds: Int64) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isAccount(account), Self.isName(name) else { return nil }
        var plain: Data?
        if let picture {
            guard let bare = Self.barePicture(picture) else { return nil }
            plain = bare
        }
        (self.account, self.name, self.picture, changedAtMilliseconds) = (account, name, plain, milliseconds)
    }

    /// The record that carries it: one per sender, so a new choice replaces
    /// the old one and two people in a zone never write the same record.
    public static func recordID(account: String) -> String {
        "preview:person-" + FilmHash.sha256Hex(Data(account.utf8))
    }

    // MARK: The payload

    /// All a payload may hold. Nothing worked out from a face is among it.
    private struct Wire: Codable {
        var type: String
        var version: Int
        var account: String
        var name: String
        var picture: Data?
        var changedAt: Int64
    }

    static let requiredKeys: Set<String> = ["type", "version", "account", "name", "changedAt"]

    public func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(Wire(type: Self.type, version: Self.version, account: account, name: name,
                                        picture: picture, changedAt: changedAtMilliseconds))
    }

    /// Reads what arrived, or nil. `creator` is who CloudKit says made the
    /// record, and `other` the zone's other person, from ``receiver(zoneName:me:members:ledger:)``:
    /// a payload speaks only for the one who wrote it. One with anything
    /// extra in it is refused whole.
    public static func read(_ data: Data, recordID: String, creator: String?, other: String?) -> ChosenPerson? {
        guard data.count <= maxPayloadBytes,
              let other, isAccount(other), creator == other, recordID == Self.recordID(account: other),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(object.keys).subtracting(["picture"]) == requiredKeys,
              let wire = try? JSONDecoder().decode(Wire.self, from: data),
              wire.type == type, wire.version == version, wire.account == other,
              let person = ChosenPerson(account: wire.account, name: wire.name, picture: wire.picture, milliseconds: wire.changedAt),
              person.name == wire.name, person.picture == wire.picture else { return nil }
        return person
    }

    private static func isAccount(_ account: String) -> Bool {
        !account.isEmpty && account != SyncAccountMap.localAlias && account.utf8.count <= 255
    }

    private static func isName(_ name: String) -> Bool {
        // Something to see, not only marks that take no room.
        guard name.unicodeScalars.contains(where: { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace }) else { return false }
        return name.count <= 80 && name.utf8.count <= 400 && name.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            // Marks that turn the direction of the text after them.
            default: return !(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value)
            }
        }
    }

    // MARK: Who may receive it

    public struct Member: Equatable, Sendable {
        /// Nil while nobody used the invitation.
        public var account: String?
        public var isOwner: Bool
        public var hasJoined: Bool

        public init(account: String?, isOwner: Bool, hasJoined: Bool) {
            (self.account, self.isOwner, self.hasJoined) = (account, isOwner, hasJoined)
        }
    }

    /// The one person who may receive `me`'s picture and name through a zone,
    /// and whose own are taken from it. Nil in a zone more people can read or
    /// may still join, in a closed one, and in every kind of zone not made for
    /// two. `members` is everyone in the share, those still invited included.
    /// `ledger` is the owner's note about a guest zone; the guest has none.
    public static func receiver(zoneName: String, me: String, members: [Member], ledger: GuestLedger?) -> String? {
        let isGuestZone = GuestZone.id(fromZoneName: zoneName) != nil
        let others: [Member] = members.filter { $0.account != me }
        guard isGuestZone || zoneName == SyncStateStore.defaultZoneName,
              isAccount(me), let mine = members.first(where: { $0.account == me }), mine.hasJoined,
              others.count == 1, others[0].hasJoined, others[0].isOwner != mine.isOwner,
              let account = others[0].account, isAccount(account) else { return nil }
        if isGuestZone, mine.isOwner {
            guard let ledger, ledger.closedAt == nil, ledger.guestAccountID == account else { return nil }
        }
        return account
    }

    // MARK: The picture

    /// The JPEG with only what is needed to draw it, or nil when it is no
    /// JPEG or too large. Everything else a file can carry (EXIF, places,
    /// comments, a second picture, data after the end) is dropped.
    static func barePicture(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count <= maxPictureBytes, bytes.starts(with: [0xFF, 0xD8]) else { return nil }
        var out: [UInt8] = [0xFF, 0xD8]
        var at = 2, hasSize = false, hasScan = false
        while at + 1 < bytes.count {
            guard bytes[at] == 0xFF else { return nil }
            let marker = bytes[at + 1]
            if marker == 0xFF { at += 1; continue }
            if marker == 0xD9 {
                out.append(contentsOf: [0xFF, 0xD9])
                return hasScan ? Data(out) : nil
            }
            guard at + 3 < bytes.count else { return nil }
            let length: Int = Int(bytes[at + 2]) * 256 + Int(bytes[at + 3])
            let end: Int = at + 2 + length
            guard end >= at + 4, end <= bytes.count else { return nil }
            let segment: [UInt8] = Array(bytes[at..<end])
            at = end
            switch marker {
            case 0xE0...0xEF, 0xFE: continue
            case 0xC4, 0xDB, 0xDD: out += segment
            case 0xC0, 0xC1, 0xC2:
                guard !hasSize, segment.count >= 10, segment[4] == 8, segment[9] == 1 || segment[9] == 3 else { return nil }
                let height: Int = Int(segment[5]) * 256 + Int(segment[6])
                let width: Int = Int(segment[7]) * 256 + Int(segment[8])
                guard (1...maxPixels).contains(width), (1...maxPixels).contains(height) else { return nil }
                hasSize = true
                out += segment
            case 0xDA:
                guard hasSize else { return nil }
                hasScan = true
                out += segment
                // The picture's own data runs to the next real marker.
                let start = at
                while at + 1 < bytes.count {
                    let next: UInt8 = bytes[at + 1]
                    let isData: Bool = bytes[at] != 0xFF || next == 0 || (next >= 0xD0 && next <= 0xD7)
                    guard isData else { break }
                    at += 1
                }
                out += bytes[start..<at]
            default: return nil
            }
        }
        return nil
    }
}
