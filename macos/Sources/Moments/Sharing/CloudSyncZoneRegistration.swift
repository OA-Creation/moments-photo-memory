// high-risk: sharing: identifies registered zones and their state folders
import CloudKit
import Foundation
import MomentsCore

/// Semantic role of one registered CloudKit zone inside `CloudSyncEngine`.
///
/// Unlike `SyncSpace` (which groups every friend/group circle under `.circle`),
/// `ZoneSlotKind` identifies each zone uniquely so multiple `.circle(id:)`
/// zones can coexist on the same `CKSyncEngine` database without colliding.
enum ZoneSlotKind: Hashable, Sendable {
    case own
    case ownPreviews
    case partnerShared
    case circle(id: String)
    /// One zone per person shared with beyond `moments-shared` (``GuestZone``).
    case guest(id: String)

    var space: SyncSpace {
        switch self {
        case .own:
            return .own
        case .ownPreviews:
            return .ownPreviews
        case .partnerShared, .guest:
            return .shared
        case .circle:
            return .circle
        }
    }

    var dailyCircleID: String? {
        switch self {
        case .partnerShared:
            return SyncModelCoding.coupleCircleID
        case .circle(let id):
            return id
        case .own, .ownPreviews, .guest:
            return nil
        }
    }

    static func resolve(space: SyncSpace, zoneID: CKRecordZone.ID) throws -> ZoneSlotKind {
        switch space {
        case .shared:
            return GuestZone.id(fromZoneName: zoneID.zoneName).map { .guest(id: $0) } ?? .partnerShared
        case .own:
            return .own
        case .ownPreviews:
            return .ownPreviews
        case .circle:
            guard let circleID = CircleZoneDiscovery.circleID(fromZoneName: zoneID.zoneName) else {
                throw CloudSyncEngineError.invalidCircleZoneName(zoneID.zoneName)
            }
            return .circle(id: circleID)
        }
    }
}

extension CloudSyncEngine {
    struct ZoneRegistration: Sendable {
        let space: SyncSpace
        let explicitKind: ZoneSlotKind?
        let zoneID: CKRecordZone.ID
        let stateFolder: URL
        let phonePushOnly: Bool
        let isPartner: Bool
        let isOwner: Bool
        let ownZoneBelongs: (@Sendable (SyncRecord) -> Bool)?
        let dailyBelongs: (@Sendable (SyncRecord) -> Bool)?
        let inboxGate: InboxShareGate?
        let othersTripsProvider: (@Sendable () -> Set<String>)?
        let sharedZoneReadyProvider: (@Sendable () -> Bool)?
        let ownerSharedTripIDsProvider: (@Sendable () -> Set<String>)?
        let recordNameKey: Data?

        init(
            space: SyncSpace,
            zoneID: CKRecordZone.ID,
            stateFolder: URL,
            phonePushOnly: Bool = false,
            isPartner: Bool = false,
            isOwner: Bool = false,
            ownZoneBelongs: (@Sendable (SyncRecord) -> Bool)? = nil,
            dailyBelongs: (@Sendable (SyncRecord) -> Bool)? = nil,
            inboxGate: InboxShareGate? = nil,
            othersTripsProvider: (@Sendable () -> Set<String>)? = nil,
            sharedZoneReadyProvider: (@Sendable () -> Bool)? = nil,
            ownerSharedTripIDsProvider: (@Sendable () -> Set<String>)? = nil,
            recordNameKey: Data? = nil
        ) {
            self.space = space
            self.explicitKind = nil
            self.zoneID = zoneID
            self.stateFolder = stateFolder
            self.phonePushOnly = phonePushOnly
            self.isPartner = isPartner
            self.isOwner = isOwner
            self.ownZoneBelongs = ownZoneBelongs
            self.dailyBelongs = dailyBelongs
            self.inboxGate = inboxGate
            self.othersTripsProvider = othersTripsProvider
            self.sharedZoneReadyProvider = sharedZoneReadyProvider
            self.ownerSharedTripIDsProvider = ownerSharedTripIDsProvider
            self.recordNameKey = recordNameKey
        }

        init(
            kind: ZoneSlotKind,
            zoneID: CKRecordZone.ID,
            stateFolder: URL,
            phonePushOnly: Bool = false,
            isPartner: Bool = false,
            isOwner: Bool = false,
            ownZoneBelongs: (@Sendable (SyncRecord) -> Bool)? = nil,
            dailyBelongs: (@Sendable (SyncRecord) -> Bool)? = nil,
            inboxGate: InboxShareGate? = nil,
            othersTripsProvider: (@Sendable () -> Set<String>)? = nil,
            sharedZoneReadyProvider: (@Sendable () -> Bool)? = nil,
            ownerSharedTripIDsProvider: (@Sendable () -> Set<String>)? = nil,
            recordNameKey: Data? = nil
        ) {
            self.space = kind.space
            self.explicitKind = kind
            self.zoneID = zoneID
            self.stateFolder = stateFolder
            self.phonePushOnly = phonePushOnly
            self.isPartner = isPartner
            self.isOwner = isOwner
            self.ownZoneBelongs = ownZoneBelongs
            self.dailyBelongs = dailyBelongs
            self.inboxGate = inboxGate
            self.othersTripsProvider = othersTripsProvider
            self.sharedZoneReadyProvider = sharedZoneReadyProvider
            self.ownerSharedTripIDsProvider = ownerSharedTripIDsProvider
            self.recordNameKey = recordNameKey
        }

        func resolveKind() throws -> ZoneSlotKind {
            if space == .ownPreviews || explicitKind == .ownPreviews {
                throw CloudSyncEngineError.previewZoneNotAllowedInSyncEngine
            }
            let derived = try ZoneSlotKind.resolve(space: space, zoneID: zoneID)
            if let explicitKind, explicitKind != derived {
                throw CloudSyncEngineError.invalidCircleZoneName(zoneID.zoneName)
            }
            return derived
        }
    }
}

/// Which zones other people can read one engine has read to the end since
/// launch, out of those it has. Until all are read, a copy of a photo can be
/// in one of them without this device knowing.
struct SharedZoneReads: Equatable {
    var wanted: Set<CKRecordZone.ID> = []
    var read: Set<CKRecordZone.ID> = []
    var isDone: Bool { wanted.isSubset(of: read) }
}

extension CloudSyncEngine {
    /// The zones other people can read, and which of them were read to the
    /// end since launch.
    var sharedZoneReads: SharedZoneReads {
        // One that is closed for now was not read; one the share left behind counts no more.
        let gone = closedShared.slot?.didEndShare == true ? closedShared.slot?.zoneID : nil
        let shared: [ZoneSlot] = knownSlots.filter { ($0.space == .shared || $0.space == .circle) && $0.isInUse && $0.zoneID != gone }
        return SharedZoneReads(
            wanted: Set(shared.map(\.zoneID)),
            read: Set(shared.filter(\.wasReadSinceStart).map(\.zoneID))
        )
    }
}

extension CloudSyncEngine.ZoneSlot {
    /// Remembers that this zone was read to the end since launch, by the
    /// engine or directly; true the first time. Unlike `zoneIsComplete` it
    /// stays so while a later fetch runs, or when that fetch finds nothing
    /// new and skips the zone. Call it after `zoneIsComplete` was set.
    func noteReadSinceStart() -> Bool {
        guard !wasReadSinceStart, coordinator.zoneIsComplete else { return false }
        wasReadSinceStart = true
        return true
    }
}
