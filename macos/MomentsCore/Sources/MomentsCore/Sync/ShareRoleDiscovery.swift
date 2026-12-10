// high-risk: sharing: infers this account's sharing role, partner and shared trips from iCloud zones and shares
import Foundation

/// Infers whether the signed-in iCloud account already participates in a
/// Moments share — and whether it is the owner or the partner — from what
/// CloudKit's private and shared databases hold.
///
/// Pure Foundation logic so Linux tests cover every branch, and both the Mac
/// and iPhone apps share the exact same rules when a new device signs in, a
/// Mac is replaced or restored without sharing settings, or local sharing
/// settings are cleared.
public enum ShareRoleDiscovery {
    /// CloudKit's `CKCurrentUserDefaultName` value, kept as a plain string so
    /// this file needs no CloudKit import.
    public static let defaultZoneOwnerName = "__defaultOwner__"

    /// One participant on a zone-wide share in the private database.
    public struct Participant: Equatable, Sendable {
        public var accountID: String?
        public var isOwner: Bool
        public var isAccepted: Bool

        public init(accountID: String? = nil, isOwner: Bool = false, isAccepted: Bool = false) {
            self.accountID = accountID
            self.isOwner = isOwner
            self.isAccepted = isAccepted
        }
    }

    /// One custom zone observed in this account's private CloudKit database.
    public struct PrivateZone: Equatable, Sendable {
        public var zoneName: String
        public var hasShare: Bool
        public var participants: [Participant]
        public var shareCreatedAt: Date?
        /// Trip IDs currently stored in this shared zone, so an owner's second
        /// device (or cleared-settings Mac) keeps the same shared scope and
        /// never unshares existing trips on its first reconcile.
        public var tripIDs: Set<String>

        public init(
            zoneName: String,
            hasShare: Bool,
            participants: [Participant] = [],
            shareCreatedAt: Date? = nil,
            tripIDs: Set<String> = []
        ) {
            self.zoneName = zoneName
            self.hasShare = hasShare
            self.participants = participants
            self.shareCreatedAt = shareCreatedAt
            self.tripIDs = tripIDs
        }
    }

    /// One zone observed in this account's shared CloudKit database.
    public struct SharedZone: Equatable, Sendable {
        public var zoneName: String
        public var ownerName: String
        public var hasShare: Bool
        public var shareOwnerAccountID: String?
        public var shareCreatedAt: Date?

        public init(
            zoneName: String,
            ownerName: String,
            hasShare: Bool = true,
            shareOwnerAccountID: String? = nil,
            shareCreatedAt: Date? = nil
        ) {
            self.zoneName = zoneName
            self.ownerName = ownerName
            self.hasShare = hasShare
            self.shareOwnerAccountID = shareOwnerAccountID
            self.shareCreatedAt = shareCreatedAt
        }
    }

    /// Everything observed across the signed-in account's private and shared
    /// databases for role discovery.
    public struct Snapshot: Equatable, Sendable {
        public var currentAccountID: String
        public var zoneName: String
        public var privateZones: [PrivateZone]
        public var sharedZones: [SharedZone]

        public init(
            currentAccountID: String,
            zoneName: String = SyncStateStore.defaultZoneName,
            privateZones: [PrivateZone] = [],
            sharedZones: [SharedZone] = []
        ) {
            self.currentAccountID = currentAccountID
            self.zoneName = zoneName
            self.privateZones = privateZones
            self.sharedZones = sharedZones
        }
    }

    /// The sharing role inferred from iCloud.
    public enum Outcome: Equatable, Sendable {
        /// No active Moments share exists in either database.
        case none
        /// This account owns the shared zone in its private database.
        /// `partnerJoined` is false while the invitation is still waiting to
        /// be accepted.
        case owner(
            partnerAccountID: String?,
            partnerJoined: Bool,
            sharingSince: Date?,
            sharedTripIDs: Set<String>
        )
        /// This account joined another person's shared zone in its shared
        /// database.
        case participant(
            zoneOwnerName: String,
            partnerAccountID: String?
        )
    }

    /// Infers this account's sharing role from a CloudKit observation snapshot.
    ///
    /// Rules (highest priority first):
    /// 1. An active private shared zone (matching `zoneName` with a live
    ///    zone-wide share) that has at least one accepted non-owner
    ///    participant resolves to `.owner(..., partnerJoined: true)`.
    /// 2. A valid shared-database zone (matching `zoneName`, live share,
    ///    non-empty `ownerName` that is neither `__defaultOwner__` nor
    ///    `currentAccountID`) resolves to `.participant(...)`. This takes
    ///    precedence over an unaccepted owner invitation (for example, if the
    ///    partner once tapped Invite by mistake before accepting the owner's
    ///    link). If multiple valid shared zones exist, the most recently
    ///    created share wins, breaking ties by `ownerName` ascending.
    /// 3. An unaccepted private shared zone (matching `zoneName` with a live
    ///    zone-wide share and no accepted non-owner participant) resolves to
    ///    `.owner(..., partnerJoined: false)`.
    /// 4. Otherwise (no matching zone, or only a private zone without a share,
    ///    or unrelated zones such as an own zone), resolves to `.none`.
    public static func infer(from snapshot: Snapshot) -> Outcome {
        let current = nonEmpty(snapshot.currentAccountID)
        let ownerCandidate = bestOwnerCandidate(in: snapshot, currentAccountID: current)
        let participantCandidate = bestParticipantCandidate(in: snapshot, currentAccountID: current)

        if let ownerCandidate, ownerCandidate.partnerJoined {
            return .owner(
                partnerAccountID: ownerCandidate.partnerAccountID,
                partnerJoined: true,
                sharingSince: ownerCandidate.sharingSince,
                sharedTripIDs: ownerCandidate.sharedTripIDs
            )
        }
        if let participantCandidate {
            return .participant(
                zoneOwnerName: participantCandidate.zoneOwnerName,
                partnerAccountID: participantCandidate.partnerAccountID
            )
        }
        if let ownerCandidate {
            return .owner(
                partnerAccountID: ownerCandidate.partnerAccountID,
                partnerJoined: false,
                sharingSince: ownerCandidate.sharingSince,
                sharedTripIDs: ownerCandidate.sharedTripIDs
            )
        }
        return .none
    }

    /// Builds the `SyncStateStore.Settings` to persist locally for a
    /// discovered outcome. Returns `nil` for `.none`.
    public static func settings(
        for outcome: Outcome,
        currentAccountID: String,
        zoneName: String = SyncStateStore.defaultZoneName
    ) -> SyncStateStore.Settings? {
        switch outcome {
        case .none:
            return nil
        case .owner(let partnerAccountID, _, let sharingSince, let sharedTripIDs):
            return SyncStateStore.Settings(
                scope: .selectedTrips(sharedTripIDs),
                partnerAccountID: partnerAccountID,
                zoneName: zoneName,
                role: .owner,
                zoneOwnerName: currentAccountID,
                sharingSince: sharingSince
            )
        case .participant(let zoneOwnerName, let partnerAccountID):
            return SyncStateStore.Settings(
                scope: .selectedTrips([]),
                partnerAccountID: partnerAccountID ?? zoneOwnerName,
                zoneName: zoneName,
                role: .participant,
                zoneOwnerName: zoneOwnerName,
                sharingSince: nil
            )
        }
    }

    // MARK: Internals

    private struct OwnerCandidate {
        var partnerAccountID: String?
        var partnerJoined: Bool
        var sharingSince: Date?
        var sharedTripIDs: Set<String>
    }

    private struct ParticipantCandidate {
        var zoneOwnerName: String
        var partnerAccountID: String?
        var shareCreatedAt: Date?
    }

    private static func bestOwnerCandidate(
        in snapshot: Snapshot,
        currentAccountID: String?
    ) -> OwnerCandidate? {
        let candidates: [OwnerCandidate] = snapshot.privateZones.compactMap { zone in
            guard zone.zoneName == snapshot.zoneName, zone.hasShare else { return nil }
            let acceptedPartners = zone.participants.filter { participant in
                guard !participant.isOwner, participant.isAccepted else { return false }
                if let accountID = nonEmpty(participant.accountID), let currentAccountID, accountID == currentAccountID {
                    return false
                }
                return true
            }
            let partnerID = acceptedPartners.compactMap { nonEmpty($0.accountID) }.sorted().first
            let tripIDs = Set(zone.tripIDs.compactMap(nonEmpty))
            return OwnerCandidate(
                partnerAccountID: partnerID,
                partnerJoined: !acceptedPartners.isEmpty,
                sharingSince: zone.shareCreatedAt,
                sharedTripIDs: tripIDs
            )
        }
        return candidates.max(by: ownerOrderedBefore)
    }

    private static func bestParticipantCandidate(
        in snapshot: Snapshot,
        currentAccountID: String?
    ) -> ParticipantCandidate? {
        let candidates: [ParticipantCandidate] = snapshot.sharedZones.compactMap { zone in
            guard zone.zoneName == snapshot.zoneName, zone.hasShare else { return nil }
            guard let ownerName = validOtherAccount(zone.ownerName, currentAccountID: currentAccountID) else {
                return nil
            }
            let partnerID = validOtherAccount(zone.shareOwnerAccountID, currentAccountID: currentAccountID) ?? ownerName
            return ParticipantCandidate(
                zoneOwnerName: ownerName,
                partnerAccountID: partnerID,
                shareCreatedAt: zone.shareCreatedAt
            )
        }
        return candidates.max(by: participantOrderedBefore)
    }

    /// True when `lhs` has lower priority than `rhs` (for `Array.max(by:)`).
    private static func ownerOrderedBefore(_ lhs: OwnerCandidate, _ rhs: OwnerCandidate) -> Bool {
        if lhs.partnerJoined != rhs.partnerJoined {
            return !lhs.partnerJoined && rhs.partnerJoined
        }
        if let dateOrder = compareDatesAscending(lhs.sharingSince, rhs.sharingSince) {
            return dateOrder
        }
        if lhs.sharedTripIDs.count != rhs.sharedTripIDs.count {
            return lhs.sharedTripIDs.count < rhs.sharedTripIDs.count
        }
        return (lhs.partnerAccountID ?? "") > (rhs.partnerAccountID ?? "")
    }

    /// True when `lhs` has lower priority than `rhs` (for `Array.max(by:)`).
    /// Prefers the most recently created share; ties break deterministically
    /// by `zoneOwnerName` ascending (smaller name wins).
    private static func participantOrderedBefore(_ lhs: ParticipantCandidate, _ rhs: ParticipantCandidate) -> Bool {
        if let dateOrder = compareDatesAscending(lhs.shareCreatedAt, rhs.shareCreatedAt) {
            return dateOrder
        }
        return lhs.zoneOwnerName > rhs.zoneOwnerName
    }

    /// Compares optional dates where a newer (later) date is greater, and a
    /// non-nil date is greater than nil. Uses `timeIntervalSinceReferenceDate`
    /// rather than `Date.>=` for macOS compatibility.
    private static func compareDatesAscending(_ lhs: Date?, _ rhs: Date?) -> Bool? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case (nil, .some):
            return true
        case (.some, nil):
            return false
        case (.some(let left), .some(let right)):
            let leftTime = left.timeIntervalSinceReferenceDate
            let rightTime = right.timeIntervalSinceReferenceDate
            if leftTime == rightTime { return nil }
            return leftTime < rightTime
        }
    }

    private static func validOtherAccount(_ raw: String?, currentAccountID: String?) -> String? {
        guard let value = nonEmpty(raw),
              value != defaultZoneOwnerName,
              value != currentAccountID else { return nil }
        return value
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return raw
    }
}
