// high-risk: sharing: discovers circle zones and routes invitations without colliding with the partner share
import Foundation

/// How an incoming CloudKit share invitation must be routed based on its zone
/// name, preventing a friend/group circle invite (`moments-circle-*`) from ever
/// overwriting the two-person couple share (`moments-shared`).
public enum ShareInvitationRoute: Equatable, Sendable {
    /// The two-person couple shared zone (`moments-shared`).
    case partnerShared(zoneName: String)
    /// A friend or small-group daily circle (`moments-circle-<circleID>`).
    case circle(circleID: String, zoneName: String)
    case friendChapter(zoneName: String)
    case unsupportedFriendChapter(zoneName: String)
    /// An unrecognized or reserved zone name (such as `moments-own`) that
    /// `accept(_:)` must refuse.
    case unknown(zoneName: String)
}

/// Discovers per-circle daily sharing zones (`moments-circle-<uuid>`) across
/// CloudKit's private and shared databases, and routes share invitations by
/// zone prefix without ever touching the couple `moments-shared` role.
public enum CircleZoneDiscovery {
    public static let zonePrefix = SyncStateStore.circleZonePrefix

    /// One discovered daily sharing circle.
    public struct DiscoveredCircle: Equatable, Hashable, Sendable {
        public let circleID: String
        public let zoneName: String
        public let role: SyncStateStore.Role
        /// CloudKit `CKRecordZone.ID.ownerName`: always
        /// ``ShareRoleDiscovery/defaultZoneOwnerName`` (`"__defaultOwner__"`)
        /// for private-database zones owned by this user, and the remote
        /// owner's zone owner name for shared-database zones.
        public let zoneOwnerName: String
        /// The circle creator's CloudKit account ID (when known).
        public let ownerAccountID: String?
        public let hasShare: Bool
        /// Sorted, deduplicated non-self accepted member account IDs observed
        /// on the zone share (when available from CloudKit).
        public let acceptedMemberAccountIDs: [String]
        public let shareCreatedAt: Date?

        public init(
            circleID: String,
            zoneName: String,
            role: SyncStateStore.Role,
            zoneOwnerName: String,
            ownerAccountID: String? = nil,
            hasShare: Bool,
            acceptedMemberAccountIDs: [String] = [],
            shareCreatedAt: Date? = nil
        ) {
            self.circleID = circleID
            self.zoneName = zoneName
            self.role = role
            self.zoneOwnerName = zoneOwnerName
            self.ownerAccountID = ownerAccountID
            self.hasShare = hasShare
            self.acceptedMemberAccountIDs = acceptedMemberAccountIDs
            self.shareCreatedAt = shareCreatedAt
        }
    }

    private static let reservedCircleIDs: Set<String> = [
        SyncStateStore.defaultZoneName,
        SyncStateStore.ownZoneName,
        SyncStateStore.ownPreviewsZoneName
    ]

    /// Extracts the circle identifier from a zone name carrying the
    /// `moments-circle-` prefix, or returns `nil` for non-circle zones
    /// (`moments-shared`, `moments-own`, empty/whitespace suffixes, or
    /// reserved/nested zone names such as `moments-circle-moments-shared`).
    public static func circleID(fromZoneName zoneName: String) -> String? {
        guard zoneName.hasPrefix(zonePrefix) else { return nil }
        let suffix = String(zoneName.dropFirst(zonePrefix.count))
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == suffix else { return nil }
        guard !suffix.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        guard !reservedCircleIDs.contains(suffix), !suffix.hasPrefix(zonePrefix) else { return nil }
        guard ChapterFriendsZone.classify(suffix) == nil else { return nil }
        return suffix
    }

    /// Routes an incoming `CKShare` invitation strictly by zone name prefix so
    /// accepting a circle invite can never overwrite the partner share settings.
    public static func routeInvitation(zoneName: String) -> ShareInvitationRoute {
        if zoneName == SyncStateStore.defaultZoneName {
            return .partnerShared(zoneName: zoneName)
        }
        switch ChapterFriendsZone.classify(zoneName) {
        case .current: return .friendChapter(zoneName: zoneName)
        case .unsupportedVersion: return .unsupportedFriendChapter(zoneName: zoneName)
        case nil: break
        }
        if let id = circleID(fromZoneName: zoneName) {
            return .circle(circleID: id, zoneName: zoneName)
        }
        return .unknown(zoneName: zoneName)
    }

    /// Discovers every owned (private database) and joined (shared database)
    /// circle zone from a CloudKit observation snapshot, ignoring
    /// `moments-shared`, `moments-own`, `moments-own-previews`, and unrelated
    /// zones.
    ///
    /// - Parameters:
    ///   - snapshot: CloudKit zone snapshot shared with ``ShareRoleDiscovery``.
    ///   - includeUnsharedOwned: When `false` (default), private circle zones
    ///     without an active zone-wide `CKShare` are ignored, matching
    ///     ``ShareRoleDiscovery``. Set `true` to also surface newly created
    ///     local circles before their first invite is created.
    public static func discover(
        from snapshot: ShareRoleDiscovery.Snapshot,
        includeUnsharedOwned: Bool = false
    ) -> [DiscoveredCircle] {
        let current = nonEmpty(snapshot.currentAccountID)
        var discovered: [DiscoveredCircle] = []

        for zone in snapshot.privateZones {
            guard let id = circleID(fromZoneName: zone.zoneName) else { continue }
            guard zone.hasShare || includeUnsharedOwned else { continue }
            let accepted = Set(
                zone.participants.compactMap { participant -> String? in
                    guard !participant.isOwner, participant.isAccepted else { return nil }
                    guard let accountID = nonEmpty(participant.accountID) else { return nil }
                    if let current, accountID == current { return nil }
                    return accountID
                }
            ).sorted()
            discovered.append(
                DiscoveredCircle(
                    circleID: id,
                    zoneName: zone.zoneName,
                    role: .owner,
                    zoneOwnerName: ShareRoleDiscovery.defaultZoneOwnerName,
                    ownerAccountID: current,
                    hasShare: zone.hasShare,
                    acceptedMemberAccountIDs: accepted,
                    shareCreatedAt: zone.shareCreatedAt
                )
            )
        }

        for zone in snapshot.sharedZones {
            guard zone.hasShare, let id = circleID(fromZoneName: zone.zoneName) else { continue }
            guard let ownerName = validOtherAccount(zone.ownerName, currentAccountID: current) else { continue }
            let ownerAccount = validOtherAccount(zone.shareOwnerAccountID, currentAccountID: current) ?? ownerName
            discovered.append(
                DiscoveredCircle(
                    circleID: id,
                    zoneName: zone.zoneName,
                    role: .participant,
                    zoneOwnerName: ownerName,
                    ownerAccountID: ownerAccount,
                    hasShare: true,
                    acceptedMemberAccountIDs: [ownerAccount],
                    shareCreatedAt: zone.shareCreatedAt
                )
            )
        }

        return discovered.sorted { lhs, rhs in
            if lhs.circleID != rhs.circleID { return lhs.circleID < rhs.circleID }
            if lhs.role.rawValue != rhs.role.rawValue { return lhs.role.rawValue < rhs.role.rawValue }
            return lhs.zoneOwnerName < rhs.zoneOwnerName
        }
    }

    private static func validOtherAccount(_ raw: String?, currentAccountID: String?) -> String? {
        guard let value = nonEmpty(raw),
              value != ShareRoleDiscovery.defaultZoneOwnerName,
              value != currentAccountID else { return nil }
        return value
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public enum SharingLabZoneWipe {
    public static func includes(_ name: String, in database: SyncDatabaseScope, labChapterPrefix: String) -> Bool {
        SyncWireNames.isCircleZoneName(name) || name.hasPrefix(labChapterPrefix)
            || (database == .sharedDatabase && name == SyncStateStore.defaultZoneName)
    }
}
