// high-risk: sharing: decides when `moments-shared` runs at all, and what counts while it does not
import CloudKit
import Foundation
import MomentsCore

/// `moments-shared` while it is closed: as its slot was last, only to be asked
/// what the zone holds and how it stands. Nothing is written through it.
final class ClosedSharedSlot {
    var slot: CloudSyncEngine.ZoneSlot?
    /// What the restored library held is not on disk yet.
    var owesNote = false
}

extension CloudSyncEngine.ZoneSlot {
    /// As if just opened: the library is compared, the zone read, and the
    /// library compared with what that brought, before anything goes out.
    func startOver() { (owesReconcile, owesRead, owesCompare) = (true, true, true) }
}

/// While it is not known who else this person shares with, or which chapters
/// came from others, `moments-shared` does not run, as if the app were not
/// open: nothing is fetched, applied, worked out or sent. Then it starts from
/// disk. Only on a Mac with a guest, a host or the flag.
extension CloudSyncEngine {
    /// The running slots, and `moments-shared` also while it is closed: its
    /// records are still in the zone, so the own zone must not take them for gone.
    var knownSlots: [ZoneSlot] { slots + [closedShared.slot].compactMap { $0 } }

    func knownSlot(_ zoneID: CKRecordZone.ID) -> ZoneSlot? {
        knownSlots.first { $0.zoneID == zoneID }
    }

    var sharedSlotWaits: Bool { closedShared.slot?.didEndShare == false }

    /// Zones CloudKit's engine leaves out. What it does not bring later is
    /// read from this device's own token.
    var zonesNotFetched: Set<CKRecordZone.ID> {
        Set([closedShared.slot?.zoneID].compactMap { $0 } + slots.filter { $0.closes || $0.owesReconcile }.map(\.zoneID))
    }

    /// Asked each time after it was worked out who is known.
    func settleSharedSlot(waits: Bool) {
        noteRestoredLibrary()
        if let slot = sharedSlot {
            let closes = waits && slot.partnerView != nil
            // Called off: a fetch may have left the zone out meanwhile.
            if slot.closes, !closes { slot.startOver() }
            slot.closes = closes
            closeSharedSlotIfDone()
        } else if !waits {
            openSharedSlot()
        }
    }

    /// Closes it once nothing is under way: what a fetch or a send began is
    /// settled and saved first. Until then no new one begins.
    func closeSharedSlotIfDone() {
        guard let slot = sharedSlot, slot.closes, !forgotten, !engineFetching, !engineSending, !directReading else { return }
        if store.context.hasChanges || libraryOwesASave { saveLocal() }
        guard !libraryOwesASave else { return }
        do {
            try slot.coordinator.flush(force: true)
        } catch {
            MomentsLog.error(.sharing, "shared-slot-not-closed", error: error)
            return
        }
        cancelOwnerExitRetry(resetBackoff: true)
        cancelSharedPreviewStream()
        // A reconcile that waits for previews must not go on with this slot.
        reconciles += 1
        closedShared.slot = slot
        do {
            try removeSlot(slot, forgetState: false, replacing: true)
        } catch {
            MomentsLog.error(.sharing, "shared-slot-not-closed", error: error)
        }
        #if DEBUG
        testFakeSyncBackend?.removePendingZoneSaves(for: slot.zoneID)
        testFakeSyncBackend?.removePendingRecordChanges(for: slot.zoneID)
        #endif
        slot.closes = false
        slot.coordinator.zoneIsComplete = false
        slot.wasReadSinceStart = false
        slot.status.isSyncing = false
        slot.status.catchingUp = slot.state.isCatchingUpAfterRestore
        closedShared.owesNote = slot.status.catchingUp
        noteRestoredLibrary()
        publish(slot: slot)
        MomentsLog.notice(.sharing, "shared-slot-closed")
    }

    /// From disk, as at a launch. The whole library is compared before the
    /// zone is read, so that what was deleted here meanwhile does not come
    /// back, and nothing is sent before it was read.
    private func openSharedSlot() {
        guard let closed = closedShared.slot, !forgotten, !closed.didEndShare else { return }
        closedShared.slot = nil
        do {
            try addSlot(closed.registration, kind: closed.kind)
        } catch {
            closedShared.slot = closed
            MomentsLog.error(.sharing, "shared-slot-not-opened", error: error)
            return
        }
        closedShared.owesNote = false
        guard let slot = sharedSlot else { return }
        if slot.coordinator.discardIgnoredPending() { try? slot.coordinator.flush() }
        slot.status.lastSync = closed.status.lastSync
        slot.zoneSavedByEngine = closed.zoneSavedByEngine
        // As on a first launch: only then is it known that there is a zone to
        // read. Saving one that exists changes nothing.
        if scope == .privateDatabase, !slot.zoneSavedByEngine, !startedFromSavedState,
           slot.state.allBaseKeys().isEmpty, !slot.state.isZonePendingDeletion {
            queueZoneSaveIfNeeded(for: slot)
        }
        slot.announcesArrivals = !slot.status.isInitialFetch && !slot.status.catchingUp
        ownZoneRead.tries = 0
        publish(slot: slot)
        MomentsLog.notice(.sharing, "shared-slot-opened")
    }

    /// After a restore, what is deleted or changed here before the zone is
    /// read has no other trace than what the library held. Tried again with
    /// the next reconcile when it fails.
    private func noteRestoredLibrary() {
        guard closedShared.owesNote, let slot = closedShared.slot, !slot.didEndShare else { return }
        do {
            let state = try SyncStateStore(folder: slot.stateFolder, scaleEnabled: isScaleEnabled)
            let records = try allRecords()
            let chosen: SharingScope? = scope == .privateDatabase ? state.loadAccountSettings().scope : nil
            let keys = try sharedKeys(for: slot, sharingScope: chosen, records: records)
            try SyncCoordinator.noteRestoredLibrary(records, sharedKeys: keys, accounts: accounts, state: state, database: scope)
            closedShared.owesNote = false
        } catch {
            MomentsLog.error(.sharing, "restored-library-not-noted", error: error)
        }
    }

    // MARK: What the zones hold and how they stand, also of a closed one

    var registeredZoneIDs: Set<CKRecordZone.ID> {
        Set(knownSlots.map(\.zoneID))
    }

    /// All currently registered `.circle(id:)` zone IDs in registration order.
    var registeredCircleZoneIDs: [CKRecordZone.ID] {
        slots.compactMap { slot in
            if case .circle = slot.kind { return slot.zoneID }
            return nil
        }
    }

    var registeredZoneKinds: [CKRecordZone.ID: ZoneSlotKind] {
        Dictionary(uniqueKeysWithValues: knownSlots.map { ($0.zoneID, $0.kind) })
    }

    var registeredSpaces: Set<SyncSpace> {
        Set(knownSlots.map(\.space))
    }

    func slotKind(for zoneID: CKRecordZone.ID) -> ZoneSlotKind? {
        knownSlot(zoneID)?.kind
    }

    func zoneID(for kind: ZoneSlotKind) -> CKRecordZone.ID? {
        slot(kind: kind)?.zoneID
    }


    var status: Status {
        primarySlot?.status ?? Status()
    }

    func status(for zoneID: CKRecordZone.ID) -> Status {
        knownSlot(zoneID)?.status ?? Status()
    }

    func status(forKind kind: ZoneSlotKind) -> Status {
        slot(kind: kind)?.status ?? Status()
    }

    func status(for space: SyncSpace) -> Status {
        slot(space: space)?.status ?? Status()
    }

    func isZoneComplete(zoneID: CKRecordZone.ID) -> Bool {
        knownSlot(zoneID)?.coordinator.zoneIsComplete ?? false
    }

    func isZoneComplete(kind: ZoneSlotKind) -> Bool {
        slot(kind: kind)?.coordinator.zoneIsComplete ?? false
    }

    func isZoneComplete(space: SyncSpace) -> Bool {
        slot(space: space)?.coordinator.zoneIsComplete ?? false
    }

    var isRebuildingPartnerLibrary: Bool {
        slot(kind: .partnerShared)?.state.isRebuildingEmptyLibrary == true
    }

    var fetchedBatchCount: Int {
        fetchedBatches
    }

    var ownZoneDeletionCount: Int {
        ownZoneRemotelyDeletedCount
    }

    func sharedZoneTripIDs() -> Set<String> {
        guard let slot = slot(kind: .partnerShared) else { return [] }
        return Set(slot.state.allBaseKeys().lazy.filter { $0.type == .trip }.map(\.id))
    }

    func currentZoneKeys(zoneID: CKRecordZone.ID) -> Set<SyncRecordKey> {
        guard let slot = knownSlot(zoneID) else { return [] }
        return Set(slot.state.allBaseKeys())
    }

    func currentZoneKeys(kind: ZoneSlotKind) -> Set<SyncRecordKey> {
        guard let slot = slot(kind: kind) else { return [] }
        return Set(slot.state.allBaseKeys())
    }

    func currentZoneKeys(space: SyncSpace) -> Set<SyncRecordKey> {
        guard let slot = slot(space: space) else { return [] }
        return Set(slot.state.allBaseKeys())
    }
}
