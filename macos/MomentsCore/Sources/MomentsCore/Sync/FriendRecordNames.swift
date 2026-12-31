// high-risk: sharing: names the records of a chapter shared with friends
import Foundation

/// The names of the records in a chapter shared with friends. They must stay
/// readable for ever: other people's devices keep them, and words name the
/// photo they belong to.
public enum FriendRecordName {
    public static let heading = "chapter1"
    /// iCloud's own name for the share of a whole zone.
    public static let share = "cloudkit.zoneshare"

    /// A chapter's record about one writer. The same account has another name
    /// in every chapter.
    public static func writer(account: String, zoneName: String) -> String {
        "writer1_" + FilmHash.sha256Hex(Data("\(zoneName)|\(account)".utf8))
    }

    /// A new written entry. A name is used once, also for the same words.
    public static func newEntry() -> String { "entry1_" + newRandom() }

    /// 32 lowercase hexadecimal digits.
    static func newRandom() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func isRandom(_ text: some StringProtocol) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// `photo12_rest` for the kind `photo` is version 12 and `rest`.
    static func split(_ name: String, kind: String) -> (version: Int, rest: Substring)? {
        guard name.hasPrefix(kind), let bar = name.firstIndex(of: "_") else { return nil }
        let digits = name[..<bar].dropFirst(kind.count)
        guard let version = plainNumber(digits) else { return nil }
        return (version, name[name.index(after: bar)...])
    }

    /// 1 to 9999, written the one normal way.
    static func plainNumber(_ digits: some StringProtocol) -> Int? {
        guard (1...4).contains(digits.utf8.count), digits.first != "0",
              digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(digits)
    }
}

/// When a shared photo was taken: day and clock time at the place, without a
/// time zone, because that would hint at the place.
public enum FriendPhotoTime: Equatable, Sendable {
    /// `20261129T142031`.
    case taken(String)
    /// No capture time. It stands by when it was added, in UTC
    /// (`20261229T211300`), so that a later one can't land between earlier
    /// ones. Nil if that can't be read either.
    case undated(added: String?)

    /// The clock time of `date` in the photo's own time zone. Undated if it
    /// is outside the years the app accepts.
    public init(captured date: Date, in timeZone: TimeZone, addedAt: Date) {
        let text = Self.clock(date, timeZone)
        self = Self.isRealTime(text) ? .taken(text) : .undated(addedAt: addedAt)
    }

    public static func undated(addedAt: Date) -> FriendPhotoTime {
        .undated(added: clock(addedAt, TimeZone(secondsFromGMT: 0)!))
    }

    /// Never fails: what isn't a real time counts as none.
    init(encoded: some StringProtocol) {
        let text = String(encoded)
        if Self.isRealTime(text) {
            self = .taken(text)
        } else if text.hasPrefix("none-"), text.hasSuffix("Z"), Self.isRealTime(String(text.dropFirst(5).dropLast())) {
            self = .undated(added: String(text.dropFirst(5).dropLast()))
        } else {
            self = .undated(added: nil)
        }
    }

    var encoded: String {
        switch self {
        case .taken(let time): time
        case .undated(let added): added.map { "none-\($0)Z" } ?? "none"
        }
    }

    /// `20261129`, nil without a date.
    public var day: String? {
        if case .taken(let time) = self { return String(time.prefix(8)) }
        return nil
    }

    private static func clock(_ date: Date, _ zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ value: Int?) -> String { (value ?? 0) < 10 ? "0\(value ?? 0)" : "\(value ?? 0)" }
        return "\(c.year ?? 0)\(two(c.month))\(two(c.day))T\(two(c.hour))\(two(c.minute))\(two(c.second))"
    }

    private static func isRealTime(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 15, bytes[8] == 84 else { return false }
        func number(_ range: Range<Int>) -> Int? {
            bytes[range].reduce(0) { sum, byte in
                sum.flatMap { (48...57).contains(byte) ? $0 * 10 + Int(byte) - 48 : nil }
            }
        }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
              let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15) else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return (1900...2200).contains(year) && (1...12).contains(month) && (1...lengths[month - 1]).contains(day)
            && hour < 24 && minute < 60 && second < 60
    }
}

/// The name of a shared photo: `photo1_<period>_<group>_<position>_<time>`.
/// It holds the photo's place in the chapter, because words under it keep
/// that place after the photo is gone. Never log it, and never build one
/// again from its parts: `name` is the text as it was read.
public struct FriendPhotoID: Hashable, Comparable, Sendable {
    public let name: String
    /// The writer's stay in the chapter in which it was added. It stands
    /// first in every version, so that an older app can take out a newer
    /// app's photos when that person leaves.
    public let period: String
    public let isNewerVersion: Bool
    /// Empty and 0 if damaged; the photo is shown all the same.
    public let group: String
    public let position: Int
    public let time: FriendPhotoTime

    /// Nil if not even the period can be read.
    public init?(name: String) {
        guard name.utf8.count <= 255, name.utf8.allSatisfy({ $0 < 128 }),
              let (version, rest) = FriendRecordName.split(name, kind: "photo") else { return nil }
        let parts = rest.split(separator: "_", omittingEmptySubsequences: false)
        guard FriendRecordName.isRandom(parts[0]) else { return nil }
        self.name = name
        period = String(parts[0])
        isNewerVersion = version != 1
        let known = version == 1 && parts.count == 4
        group = known && FriendRecordName.isRandom(parts[1]) ? String(parts[1]) : ""
        position = known ? FriendRecordName.plainNumber(parts[2]) ?? 0 : 0
        time = known ? FriendPhotoTime(encoded: parts[3]) : .undated(added: nil)
    }

    /// New names for one selection, in the order it was made. A second try
    /// by hand needs new ones.
    public static func newGroup(_ times: [FriendPhotoTime], period: String) -> [FriendPhotoID] {
        let group = FriendRecordName.newRandom()
        return times.enumerated().compactMap { index, time in
            FriendPhotoID(name: "photo1_\(period)_\(group)_\(index + 1)_\(time.encoded)")
        }
    }

    /// By day and clock time, then in the order of selection; photos without
    /// a date last. The same on every device, with or without the photo.
    public static func < (a: FriendPhotoID, b: FriendPhotoID) -> Bool { a.orderKey < b.orderKey }

    public static func == (a: FriendPhotoID, b: FriendPhotoID) -> Bool { a.name == b.name }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }

    private var orderKey: (Int, String, String, Int, String) {
        switch time {
        case .taken(let text): (0, text, group, position, name)
        case .undated(let added): (1, added ?? "", group, position, name)
        }
    }
}

/// What a log may say about an error in a friend chapter: its kind and
/// number. CloudKit's own description can hold record names, and with them
/// when a photo was taken.
public enum FriendErrorLog {
    public static func text(for error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}
