// high-risk: sharing: decides what goes into the zone of one person shared with
import CloudKit
import Foundation
import MomentsCore
import SwiftData

/// What this person's two engines tell each other about guest zones: the one
/// for the shared database reads the zones they are a guest in, the one for
/// the private database has the own zone and the ledgers. Made by whoever
/// registers the zones, before either engine starts.
final class GuestBoard: @unchecked Sendable {
    private let lock = NSLock()
    private let everyHost: Set<String>
    private var awaited: Set<CKRecordZone.ID>
    private var trips = Set<String>()
    private var ownZone = KnownGuests.OwnZone.notRead

    /// `hosts`: everyone whose guest this person is or ever was. `zones`: the
    /// zones they are a guest in now.
    init(hosts: Set<String> = [], zones: Set<CKRecordZone.ID> = []) {
        everyHost = hosts.union(zones.map(\.ownerName))
        awaited = zones
    }

    var hosts: Set<String> { everyHost }

    /// Chapters that came from those zones: not this person's to share or to
    /// keep in the own zone. Nil until every one of the zones has told.
    var othersTrips: Set<String>? { lock.withLock { awaited.isEmpty ? trips : nil } }

    /// Only adds: a chapter that left its zone may be in the library a while longer.
    func note(_ found: Set<String>, from zone: CKRecordZone.ID) {
        lock.withLock {
            trips.formUnion(found)
            awaited.remove(zone)
        }
    }

    var ownZoneAnswer: KnownGuests.OwnZone { lock.withLock { ownZone } }
    func noteOwnZone(_ answer: KnownGuests.OwnZone) { lock.withLock { ownZone = answer } }
}

/// How the views of one engine's zones reach the board, which comes after them.
final class GuestBoardLink {
    var board: GuestBoard?
    /// Everything counts as somebody else's while that is not known.
    func isOthersTrip(_ id: String) -> Bool {
        guard let board else { return false }
        return board.othersTrips?.contains(id) ?? true
    }
    var knowsOthersTrips: Bool { board.map { $0.othersTrips != nil } ?? true }
}

extension CloudSyncEngine.ZoneSlot {
    /// Nothing leaves a guest zone before what may be in it was worked out:
    /// after a launch, and after the ledger changed.
    var holdsSends: Bool {
        if formats?.needsUpdate == true { return true }
        guard let guest else { return waitsForGuests }
        return isShut || owesRead || guest.isHeld || guest.owesScope || !guest.knowsOthersTrips
    }

    /// `moments-shared` was opened anew, or closes: nothing of it goes out
    /// before the library was compared, the zone read, and both compared again.
    var waitsForGuests: Bool { guest == nil && (closes || owesReconcile || owesRead || owesCompare) }

    /// The library as `moments-shared` may see it on a Mac; a guest zone has
    /// its own, and the iPhone's `moments-shared` does not know guests yet.
    static func partnerView(
        _ kind: ZoneSlotKind, _ accounts: SyncAccountMap, _ store: SwiftDataSyncStore, _ state: SyncStateStore,
        _ link: GuestBoardLink, isPhone: Bool
    ) -> PartnerZoneView? {
        guard kind == .partnerShared, !isPhone else { return nil }
        let view = PartnerZoneView(
            library: store, currentAccountID: accounts.currentAccountID, partnerAccountID: accounts.partnerAccountID,
            guests: CloudSyncEngine.knownGuests(in: store.context.container, board: nil, ownZone: .notRead),
            isOthersTrip: { [link] in link.isOthersTrip($0) }
        )
        view.zoneVersion = { [state] key in state.base(for: key) }
        return view
    }
}

extension CloudSyncEngine {
    /// Without a ledger, a board or the flag there is nobody else, and
    /// `moments-shared` goes on as before.
    static func knownGuests(in container: ModelContainer, board: GuestBoard?, ownZone: KnownGuests.OwnZone) -> KnownGuests {
        knownGuests(CrossDeviceSyncKeys.allGuestLedgers(from: container), board: board, ownZone: ownZone)
    }

    private static func knownGuests(
        _ ledgers: [(id: String, ledger: GuestLedger?)], board: GuestBoard?, ownZone: KnownGuests.OwnZone
    ) -> KnownGuests {
        let isInUse = board != nil || GuestSharingFlag.isEnabled()
        guard !ledgers.isEmpty || isInUse else { return .none }
        return KnownGuests(ledgers: ledgers.map(\.ledger), hosts: board?.hosts ?? [], ownZone: ownZone, isFlagOn: isInUse)
    }

    func setGuestBoard(_ board: GuestBoard) {
        guestBoard = board
        linkGuestBoard()
        refreshKnownGuests()
        for slot in slots where slot.partnerView.map({ $0.guests != .none }) == true {
            slot.startOver()
        }
    }

    /// Every slot, also one added later, asks the same board.
    func linkGuestBoard() {
        guard let guestBoard else { return }
        for slot in slots {
            slot.guestLink.board = guestBoard
            noteReceivedTrips(slot)
        }
    }

    /// Tells the board which chapters a zone this person is a guest in
    /// brought. After a restore the library may hold some that this device's
    /// record of the zone no longer names: then it waits for the whole zone.
    func noteReceivedTrips(_ slot: ZoneSlot) {
        guard let guestBoard, slot.guest != nil, scope == .sharedDatabase, !slot.state.isCatchingUpAfterRestore else { return }
        let keys = slot.state.allBaseKeys()
        guard !slot.owesRead || !keys.isEmpty else { return }
        guestBoard.note(Set(keys.filter { $0.type == .trip }.map(\.id)), from: slot.zoneID)
    }

    /// The zone will not be read any more, so nobody may wait for it. Which
    /// chapters were its owner's is told by their photos too: after a restore
    /// this device may not know the zone's records.
    func giveUpReceivedTrips(_ slot: ZoneSlot) {
        guard let guestBoard, let guest = slot.guest, scope == .sharedDatabase else { return }
        do {
            let received = OwnZoneScope.receivedTrips(records: try allRecords(), accounts: guest.accounts)
            let known = slot.state.allBaseKeys().filter { $0.type == .trip }.map(\.id)
            guestBoard.note(received.union(known), from: slot.zoneID)
        } catch {
            MomentsLog.error(.sharing, "guest-chapters-not-read", error: error)
        }
    }

    /// Whether what the ledger says now is known here: the row on disk, and
    /// what another device sent last.
    func hasReadableLedger(_ guest: GuestSlot) -> Bool {
        guard scope == .privateDatabase else { return true }
        guard CrossDeviceSyncKeys.loadGuestLedger(id: guest.id, from: store.context.container) != nil else { return false }
        let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: guest.id)))
        guard let sent = slots.first(where: { $0.kind == .own })?.state.base(for: key) else { return true }
        return SyncMerger.decodeGuestLedger(sent.string("memberPersonIDs")) != nil
    }

    /// Who else this person shares with, asked anew before each time it is
    /// worked out what is shared.
    func refreshKnownGuests() {
        let ledgers = CrossDeviceSyncKeys.allGuestLedgers(from: store.context.container)
        let own = slots.first { $0.kind == .own }?.coordinator
        // An engine without the own zone and without a board has no guest zone
        // next to it, so nothing of someone unknown can be in the library.
        var answer = guestBoard?.ownZoneAnswer ?? .readToItsEnd
        if let own {
            answer = own.completedReads > 0 && !mayMissLedger ? .readToItsEnd : ownZoneRead.isMissing ? .doesNotExist : .notRead
            guestBoard?.noteOwnZone(answer)
        }
        let known = Self.knownGuests(ledgers, board: guestBoard, ownZone: answer)
        let waits = known.waitsFor != nil || guestBoard.map { $0.othersTrips == nil } == true
        settleSharedSlot(waits: waits)
        // What a pass began is settled with the people known so far.
        if !waits { sharedSlot?.partnerView?.guests = known }
        guard let own else { return }
        let received = guestBoard?.othersTrips ?? []
        if ledgers.isEmpty, received.isEmpty {
            own.isSharedWithGuest = nil
        } else {
            let shared = ledgers.reduce(into: received) { $0.formUnion($1.ledger?.sharedTripIDs ?? []) }
            own.isSharedWithGuest = { shared.contains($0) }
        }
    }

    /// Chapters that zones this person is a guest in brought: they stay out of
    /// the own zone. Nil while that is not known; the own zone then waits.
    var tripsFromHosts: Set<String>? {
        guard let guestBoard else { return [] }
        return guestBoard.othersTrips
    }

    /// Works out what each guest zone holds and queues the difference. One
    /// that may not send yet is left for the next pass.
    func reconcileGuestSlots(_ records: inout [SyncRecord]) throws {
        defer { makeGuestPictures() }
        for slot in slots {
            guard let guest = slot.guest else { continue }
            noteReceivedTrips(slot)
            settleGuestPictures(in: slot, records: records)
            guard !slot.isShut, !slot.owesRead, slot.coordinator.zoneIsComplete, guest.knowsOthersTrips, !mayMissLedger, hasReadableLedger(guest) else {
                guest.owesScope = true
                continue
            }
            let sync = slot.coordinator
            // The view shows others' photos as the zone has them, so a move
            // of one made here is found in the library itself.
            if sync.putBackMoves(in: records, live: { [store] in store.record(for: $0) }) {
                try saveLibrary()
                records = try allRecords()
            }
            if slot.state.isCatchingUpAfterRestore {
                let (all, held) = try guestScope(slot, seen: guest.local.visibleAfterRestore(records))
                if try sync.finishCatchingUpAfterRestore(localRecords: all, sharedKeys: held, saveLibrary: { try self.saveLibrary() }) {
                    records = try allRecords()
                }
                if !slot.state.isCatchingUpAfterRestore {
                    slot.status.catchingUp = false
                    publish(slot: slot)
                    noteReceivedTrips(slot)
                }
            }
            // The zone was read by its ID since launch, so it is still there.
            if slot.state.isConfirmingShareAfterRestore { try slot.state.finishConfirmingShareAfterRestore() }
            let (seen, keys) = try guestScope(slot, seen: guest.local.visible(records))
            chooseGuestPictures(for: slot, guest, photos: Set(keys.lazy.filter { $0.type == .mediaItem }.map(\.id)))
            sync.releaseHolds(outside: keys)
            // Always the whole library: what one record may show can change
            // with another one.
            sync.reconcileSharedSnapshot(seen, keys: keys, memoryChanges: nil)
            guest.owesScope = false
        }
    }

    private func guestScope(
        _ slot: ZoneSlot, seen: [SyncRecord]
    ) throws -> (seen: [SyncRecord], keys: Set<SyncRecordKey>) {
        var seen = seen
        // The owner's ledger says which chapters; a guest adds to those the zone has.
        let chosen: SharingScope? = scope == .privateDatabase ? .selectedTrips(slot.guest?.ledger?.sharedTripIDs ?? []) : nil
        var keys = try sharedKeys(for: slot, sharingScope: chosen, records: seen)
        // A preview whose file is not on this device was not deleted.
        let listed = Set(seen.lazy.filter { $0.type == .previewAsset }.map(\.key))
        for key in slot.state.allBaseKeys() where key.type == .previewAsset && !listed.contains(key) {
            guard let photo = SwiftDataSyncStore.mediaID(previewID: key.id), keys.contains(SyncRecordKey(.mediaItem, photo)),
                  let held = slot.state.base(for: key) else { continue }
            seen.append(held)
            keys.insert(key)
        }
        return (seen, keys)
    }
}
