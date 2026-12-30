// high-risk: sharing: keeps chapters shared with friends out of the library's sync
import CloudKit
import MomentsCore

/// A chapter shared with friends is read by its own page. The engines that
/// sync the library share its databases with it, but never fetch it, and
/// drop whatever of it iCloud hands over anyway: only a zone with a slot is
/// ever decoded or acted on, and a friend zone gets none
/// (`ZoneSlotKind.resolve`).
extension CloudSyncEngine {
    /// What the engine may fetch. With friend chapters on, only the zones it
    /// syncs, looked up at each fetch: a friend zone joined on another device
    /// has a name nobody here has seen, so it can't be excluded by name, and
    /// a zone registered later is in from the next fetch on. With the switch
    /// off, everything but the excluded zones, as always.
    func libraryFetchScope(_ requested: CKSyncEngine.FetchChangesOptions.Scope) -> CKSyncEngine.FetchChangesOptions.Scope {
        let scope = Self.fetchChangesScope(requested: requested, excludedZoneIDs: excludedZoneIDs)
        guard FriendChapterFlag.isEnabled else { return scope }
        return Self.scope(scope, within: Set(slotsByZoneID.keys), primary: zoneID)
    }

    /// `requested` narrowed to `registered`. An empty list might be read as
    /// "everything", so then only the engine's primary zone is named; what
    /// comes from it without a slot is dropped.
    static func scope(
        _ requested: CKSyncEngine.FetchChangesOptions.Scope,
        within registered: Set<CKRecordZone.ID>,
        primary: CKRecordZone.ID
    ) -> CKSyncEngine.FetchChangesOptions.Scope {
        let allowed = registered.filter { requested.contains($0) }
        return .zoneIDs(allowed.isEmpty ? [primary] : Array(allowed))
    }
}
