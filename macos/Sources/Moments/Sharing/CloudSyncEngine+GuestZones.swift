// high-risk: sharing: registers, reads and stops the zone of one person shared with
import CloudKit
import Foundation
import MomentsCore
import SwiftData

/// What an engine tells about one guest zone. Never about `moments-shared`.
enum GuestZoneEvent: Equatable, Sendable {
    /// iCloud brought or took the zone's share: who is in it may have changed.
    case shareChanged
    /// The zone is gone, or this person was taken out of it.
    case ended
}

/// What one ``CloudSyncEngine/ZoneSlot`` keeps for a guest zone.
final class GuestSlot {
    let id: String
    let registration: CloudSyncEngine.ZoneRegistration
    /// The two people of this zone. The library keeps today's pair.
    let accounts: SyncAccountMap
    /// The library as this zone may see it.
    let local: GuestZoneView
    let link: GuestBoardLink
    /// On the owner's devices: who joined and what they are shown.
    fileprivate(set) var ledger: GuestLedger?
    /// The own zone was read first, so what this zone brings may be applied.
    /// Stays so for this slot's life.
    fileprivate(set) var isOpen = false
    /// What the zone may hold has to be worked out before anything is sent:
    /// from launch, and again when the ledger changed.
    var owesScope = true
    /// The pictures the zone brought; nil where the app keeps no previews.
    let pictures: ZonePictures?
    /// The pictures made here for this zone, until it has them.
    let made: MadePictures?
    /// Photos whose picture from this zone changed: the screens look again.
    var changedPictures: Set<String> { get { changes.photos } set { changes.photos = newValue } }
    private let changes: Changes
    private final class Changes { var photos = Set<String>() }

    /// The guest left: nothing new goes to them while the zone is read once more.
    var isHeld: Bool { hold != nil }
    /// Tells one time of holding from the next, and which one a listing of the
    /// whole zone began in.
    fileprivate(set) var hold: UUID?
    var listedHold: UUID?

    /// Nil for any other kind of zone.
    init?(
        _ registration: CloudSyncEngine.ZoneRegistration, _ kind: ZoneSlotKind, _ scope: SyncDatabaseScope,
        _ library: SyncAccountMap, _ store: SwiftDataSyncStore, _ state: SyncStateStore, _ link: GuestBoardLink
    ) throws {
        guard case .guest(let id) = kind else { return nil }
        let isOwner: Bool = scope == .privateDatabase
        let ledger: GuestLedger? = isOwner ? CrossDeviceSyncKeys.loadGuestLedger(id: id, from: store.context.container) : nil
        // CloudKit names a zone in the shared database after its owner's account.
        let other: String? = isOwner ? ledger?.guestAccountID : registration.zoneID.ownerName
        let view = GuestZoneView(
            library: store, side: isOwner ? .owner : .guest,
            currentAccountID: library.currentAccountID, otherAccountID: other,
            isOthersTrip: { [link] in isOwner && link.isOthersTrip($0) }
        )
        view.zoneVersion = { [state] key in state.base(for: key) }
        self.id = id
        self.registration = registration
        let pictures = store.previews.map { ZonePictures(zoneID: id, in: $0) }
        let changes = Changes()
        self.changes = changes
        let made = store.previews.map { MadePictures(zoneID: id, in: $0) }
        view.removePicture = { [changes] photo in
            pictures?.remove(mediaID: photo)
            changes.photos.insert(photo)
        }
        view.isSentByMe = { [state] key in
            guard let fields = state.baseEntry(for: key)?.systemFields,
                  let creator = CloudKitRecordCoding.decodeSystemFields(fields)?.creatorUserRecordID?.recordName else { return false }
            return creator == CKCurrentUserDefaultName || creator == library.currentAccountID
        }
        view.madePicture = { made?.record(of: $0) }
        self.pictures = pictures
        self.made = made
        self.accounts = SyncAccountMap(currentAccountID: library.currentAccountID, partnerAccountID: other)
        self.local = view
        self.link = link
        self.ledger = ledger
        try saveSettings(to: state)
    }

    /// Only the owner's side hides chapters of other people.
    var knowsOthersTrips: Bool { registration.zoneID.ownerName != CKCurrentUserDefaultName || link.knowsOthersTrips }

    /// Whom the zone is shared with now; nil while nobody joined and after it closed.
    var otherAccountID: String? { ledger?.closedAt == nil ? accounts.partnerAccountID : nil }

    /// The coordinator reads what is shared next to its state (``SyncStateStore/loadAccountSettings()``).
    fileprivate func saveSettings(to state: SyncStateStore) throws {
        let isOwner: Bool = registration.zoneID.ownerName == CKCurrentUserDefaultName
        let settings = SyncStateStore.Settings(
            scope: .selectedTrips(ledger?.sharedTripIDs ?? []),
            partnerAccountID: accounts.partnerAccountID,
            zoneName: registration.zoneID.zoneName,
            role: isOwner ? .owner : .participant,
            zoneOwnerName: isOwner ? nil : registration.zoneID.ownerName,
            sharingSince: ledger?.joinedAt
        )
        if state.loadSettings() != settings { try state.saveSettings(settings) }
    }
}

extension CloudSyncEngine.ZoneSlot {
    /// Not to be read now, and nothing it brings is applied: ``owesRead`` then
    /// says that something may be missing here, from launch (what an earlier
    /// launch left out is not noted) until a direct read reaches the end. A
    /// guest zone waits for the own zone and for its guest, and stays shut once
    /// it ended or is being deleted; `moments-shared` waits for a whole reconcile.
    var isShut: Bool {
        if formats?.needsUpdate == true { return true }
        guard let guest else { return closes || owesReconcile }
        return !guest.isOpen || didEndShare || state.isZonePendingDeletion
    }

    /// What comes now is left out (``CloudSyncEngine/admitted(_:_:)``), so
    /// no read of the zone counts as whole, for the format and device list either.
    var leavesOut: Bool { (guest != nil || owesReconcile) && isShut }

    /// The controller makes a guest zone, with its share. Made again here it
    /// would have none, and one guest is all a zone ever gets.
    var neverMakesZone: Bool { recoveringCircle || guest != nil }

    /// May be added to an engine that has read past the zone already.
    var joinsLate: Bool { space == .circle || guest != nil }

    /// A guest zone counts only while somebody is in it. Before that and after
    /// it ended it is never read, and nothing may wait for that.
    var isInUse: Bool {
        guard let guest else { return true }
        return guest.otherAccountID != nil && !didEndShare && !state.isZonePendingDeletion
    }

    var hasSharedChanges: Bool {
        space == .shared && (guest == nil || !holdsSends) && coordinator.hasChangesToSend()
    }

    /// Whether a zone needs one more pass before it can send, because this
    /// person shares with several people: to be read, to have its scope worked out, or to read what it takes out.
    var guestIsBehind: Bool {
        guard isInUse, formats?.needsUpdate != true else { return false }
        guard let guest else { return waitsForGuests }
        // A photo to take back waits for the own zone, which only a pass reads.
        if phoneWriter?.awaitsOwnZone == true { return true }
        return owesRead || guest.owesScope || !coordinator.unresolvedExitReads().isEmpty
    }

    /// Whether this zone needs a pass that reads the own zone first.
    var awaitsRead: Bool {
        guestIsBehind || (hasSharedChanges && coordinator.ownZoneUnreadInPass?() == true)
    }
}

extension CloudSyncEngine {
    /// Adds one person's zone without touching any other. The zone exists by
    /// then, and on the owner's devices its ledger is saved. False when it is
    /// registered already.
    @discardableResult
    func registerGuestSlot(_ registration: ZoneRegistration) throws -> Bool {
        guard !forgotten else { return false }
        let kind = try registration.resolveKind()
        let isOwned: Bool = registration.zoneID.ownerName == CKCurrentUserDefaultName
        guard case .guest = kind, isOwned == (scope == .privateDatabase) else {
            throw CloudSyncEngineError.notAGuestZone
        }
        if slotsByZoneID[registration.zoneID] != nil { return false }
        guard zoneID(for: kind) == nil else { throw CloudSyncEngineError.duplicateZoneOrSpace }
        try addSlot(registration, kind: kind)
        openGuestZones()
        scheduleOwnZoneRead()
        MomentsLog.notice(.sharing, "guest-slot-registered")
        return true
    }

    /// Stops one person's zone alone. Without `forgetState` its folder keeps
    /// what the zone held (``currentZoneKeys(zoneID:)`` after registering again).
    @discardableResult
    func unregisterGuestSlot(zoneID: CKRecordZone.ID, forgetState: Bool = false) throws -> Bool {
        guard let slot = slotsByZoneID[zoneID], slot.guest != nil else { return false }
        slot.didEndShare = true
        giveUpReceivedTrips(slot)
        try removeSlot(slot, forgetState: forgetState)
        MomentsLog.notice(.sharing, "guest-slot-unregistered")
        return true
    }

    func holdGuestZone(zoneID: CKRecordZone.ID, _ isHeld: Bool) {
        guard let slot = slotsByZoneID[zoneID], let guest = slot.guest else { return }
        guard isHeld else {
            (guest.hold, guest.listedHold) = (nil, nil)
            return
        }
        guest.hold = guest.hold ?? UUID()
        // Without it the next direct read lists the whole zone. Only that says
        // that nothing is missing: other reads move past what did not come.
        if guest.listedHold != guest.hold { slot.directReadToken.remove() }
    }

    /// Whether everything in the zone was read since it was held, and is saved.
    func wasReadWhileHeld(zoneID: CKRecordZone.ID) -> Bool {
        guard let slot = slotsByZoneID[zoneID], let guest = slot.guest, let hold = guest.hold else { return false }
        return guest.listedHold == hold && !slot.isShut && !slot.owesRead && slot.coordinator.zoneIsComplete && !libraryOwesASave
    }

    /// How many changes a guest zone still lacks, words being written too, as
    /// of the last time the library was compared with it. Nil when it could not
    /// be, also since ``owesComparison(zoneID:)``.
    func unsentCount(zoneID: CKRecordZone.ID) -> Int? {
        guard let slot = slotsByZoneID[zoneID], let guest = slot.guest, !slot.isShut, !slot.owesRead, !guest.owesScope else { return nil }
        return slot.coordinator.pending.count
    }

    /// What was found before does not count any more: a comparison that fails
    /// must not leave an older count standing. Nothing is sent there until then.
    func owesComparison(zoneID: CKRecordZone.ID) { slotsByZoneID[zoneID]?.guest?.owesScope = true }

    /// The words this zone waits for count as finished, whatever box is open.
    func finishWords(zoneID: CKRecordZone.ID) {
        guard let slot = slotsByZoneID[zoneID] else { return }
        UnfinishedWords.shared.leave(holding: slot.coordinator.savesBeingWritten())
    }

    func setGuestZoneHandler(_ handler: (@Sendable (CKRecordZone.ID, GuestZoneEvent) -> Void)?) {
        onGuestZone = handler
    }

    /// The ledger was saved here, or another device of the owner's changed it.
    /// A zone whose guest became known, or that closed, starts anew: nothing
    /// it held back was applied, so it is read whole.
    func refreshGuestSlots() {
        refreshKnownGuests()
        guard scope == .privateDatabase else { return }
        sendGuestLedgersFromPhone()
        for slot in slots {
            guard let guest = slot.guest,
                  let ledger = CrossDeviceSyncKeys.loadGuestLedger(id: guest.id, from: store.context.container),
                  ledger != guest.ledger else {
                // Also when one cannot be read: what it says is not known then.
                if let guest = slot.guest, !hasReadableLedger(guest) { guest.owesScope = true }
                continue
            }
            // As for today's scope: what is shared is worked out first.
            ownZoneRead.readsAtPassStart = nil
            let isSamePerson: Bool = ledger.guestAccountID == guest.ledger?.guestAccountID
            do {
                if isSamePerson, (ledger.closedAt == nil) == (guest.ledger?.closedAt == nil) {
                    guest.ledger = ledger
                    guest.owesScope = true
                    try guest.saveSettings(to: slot.state)
                } else {
                    slot.didEndShare = true
                    try removeSlot(slot, forgetState: false, replacing: true)
                    if !isSamePerson { slot.directReadToken.remove() }
                    try addSlot(guest.registration, kind: slot.kind)
                }
            } catch {
                MomentsLog.error(.sharing, "guest-slot-not-refreshed", error: error)
            }
        }
        openGuestZones()
    }

    /// Opens the guest zones that may be read now: the own zone was read to
    /// its end since launch, so what it says about this person's photos is
    /// known, and on the owner's devices it already says who the guest is, so
    /// their other devices learn it before anything of the guest's.
    func openGuestZones() {
        refreshKnownGuests()
        // One that is unread may say that a zone closed.
        guard !mayMissLedger else { return }
        let own = slots.first { $0.kind == .own }
        for slot in slots {
            guard let guest = slot.guest, !guest.isOpen, let other = guest.otherAccountID,
                  let ownZone = slot.coordinator.ownZone, ownZone.completedReads() > 0 || ownZone.isMissing() else { continue }
            if scope == .privateDatabase {
                let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: guest.id)))
                let sent = SyncMerger.decodeGuestLedger(own?.state.base(for: key)?.string("memberPersonIDs"))
                guard sent?.guestAccountID == other else { continue }
            }
            guest.isOpen = true
            // Words written before the app was closed, on a photo that is on
            // its way out: the first fetch may bring a move of it.
            if let writer = slot.phoneWriter, !slot.coordinator.authorizedZoneRemovals.isEmpty,
               let records = try? store.allRecordsWithoutPreviews() { writer.noteWordsWrittenBefore(localRecords: records) }
        }
    }

    /// Of what a fetch brought, what may be applied now. CloudKit's engine
    /// reads every zone of the database, also one still shut, and does not
    /// bring the same again. A direct read does: its token stays before what
    /// was left out, also when the zone shuts while it runs (`all` is false).
    func admitted(
        _ modifications: [CKRecord], _ deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)]
    ) -> (modifications: [CKRecord], deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)], all: Bool) {
        let closed = closedShared.slot?.zoneID
        guard closed != nil || slots.contains(where: { $0.guest != nil || $0.owesReconcile }) else { return (modifications, deletions, true) }
        var all = true
        var shares = Set<CKRecordZone.ID>()
        func passes(_ zoneID: CKRecordZone.ID, _ type: CKRecord.RecordType) -> Bool {
            if zoneID == closed {
                all = false
                return false
            }
            guard let slot = slotsByZoneID[zoneID], slot.guest != nil || slot.owesReconcile else { return true }
            if Self.isShare(recordType: type, zoneID: zoneID, of: slot.zoneID) {
                guard slot.guest != nil else { return true }
                shares.insert(zoneID)
                return false
            }
            guard slot.isShut else { return true }
            slot.owesRead = true
            all = false
            return false
        }
        let kept = modifications.filter { (record: CKRecord) -> Bool in
            passes(record.recordID.zoneID, record.recordType) && !isFilmOrMotion(record)
        }
        let gone = deletions.filter { (deletion: (id: CKRecord.ID, type: CKRecord.RecordType)) -> Bool in
            passes(deletion.id.zoneID, deletion.type)
        }
        for zoneID in shares { onGuestZone?(zoneID, .shareChanged) }
        return (kept, gone, all)
    }

    /// The zone is gone for good. What it held stays known, for whoever
    /// decides what happens to it, until the slot is unregistered.
    func guestZoneEnded(_ slot: ZoneSlot) {
        guard slot.guest != nil, !slot.didEndShare, !forgotten else { return }
        slot.didEndShare = true
        giveUpReceivedTrips(slot)
        slot.inFlight.removeAll()
        if let engine { removePendingChanges(for: slot.zoneID, from: engine) }
        MomentsLog.notice(.sharing, "guest-zone-ended")
        publish(slot: slot)
        onGuestZone?(slot.zoneID, .ended)
    }

    #if DEBUG
    func testGuest(_ zoneID: CKRecordZone.ID) -> (isShut: Bool, owesRead: Bool, owesScope: Bool, guest: String?, needsDeviceList: Bool)? {
        guard let slot = slotsByZoneID[zoneID], let guest = slot.guest else { return nil }
        return (slot.isShut, slot.owesRead, guest.owesScope, guest.otherAccountID, slot.formats?.needsDeviceList == true)
    }
    #endif
}
