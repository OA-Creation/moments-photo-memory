// high-risk: sharing: identifies a friend chapter by its full zone and database
import Foundation

public struct FriendChapterZone: Hashable, Sendable {
    private static let prefix = "moments-friends-v"
    private static let version = "1"

    public let zoneName: String
    public let zoneOwnerName: String
    public let database: SyncDatabaseScope

    public init?(zoneOwnerName: String) {
        self.init(
            zoneName: Self.prefix + Self.version + "-" + UUID().uuidString,
            zoneOwnerName: zoneOwnerName,
            database: .privateDatabase
        )
    }

    public init?(zoneName: String, zoneOwnerName: String, database: SyncDatabaseScope) {
        guard !zoneOwnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.classify(zoneName) == .current else { return nil }
        self.zoneName = zoneName
        self.zoneOwnerName = zoneOwnerName
        self.database = database
    }

    /// The owner as iCloud is to be asked for the zone. Whoever is signed in
    /// is called by the placeholder there: under the account's own name
    /// CloudKit gives the share another spelling than the records, and splits
    /// a request that has both (measured 12-30).
    public var cloudOwnerName: String {
        database == .privateDatabase ? FriendWriting.currentUser : zoneOwnerName
    }

    public enum NameKind: Equatable, Sendable {
        case current
        case unsupportedVersion
    }

    public static func classify(_ name: String) -> NameKind? {
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        guard let separator = rest.firstIndex(of: "-") else { return nil }
        let number = rest[..<separator]
        guard !number.isEmpty, number.count == 1 || number.first != "0",
              number.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let suffix = String(rest[rest.index(after: separator)...])
        guard suffix.utf8.count == 36, UUID(uuidString: suffix)?.uuidString == suffix else { return nil }
        return number == version ? .current : .unsupportedVersion
    }
}
