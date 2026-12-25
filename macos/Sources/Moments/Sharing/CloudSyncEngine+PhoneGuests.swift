// high-risk: sharing: when the iPhone sends to and takes out of the zone of one person shared with
import CloudKit
import Foundation
import MomentsCore

/// The iPhone never reconciles. Beside its person's own edits it passes over
/// a whole zone only where that is a guest zone.
extension CloudSyncEngine.ZoneSlot {
    /// Passed over as a whole (``CloudSyncEngine/settlePhoneZones()``), not
    /// by the phone's catch-up after a fetch. Never without a guest.
    var settlesAsWhole: Bool { phoneWriter != nil && guest != nil }

    /// What the zone holds has to be compared anew before anything else goes.
    var owesPhonePass: Bool {
        get { guest?.owesScope ?? !didPhoneLaunchCatchUp }
        set {
            guest?.owesScope = newValue
            didPhoneLaunchCatchUp = !newValue
        }
    }

    /// Tags, places, chapters and photos go to a guest only with a whole pass.
    func notePhoneEdits(_ saved: Set<SyncRecordKey>, _ deleted: Set<SyncRecordKey>) {
        guard guest != nil else { return }
        let isLibrary: (SyncRecordKey) -> Bool = { (key: SyncRecordKey) -> Bool in
            if case .shared = key.type.spec.ownership { return key.type.spaces.contains(.shared) }
            return false
        }
        if saved.contains(where: isLibrary) || deleted.contains(where: isLibrary) { owesPhonePass = true }
    }
}

extension CloudSyncEngine {
    /// Passes over each zone that waits for it and was read to its end. One
    /// that may not send yet is left for the next pass, as on the Mac.
    /// Pictures that could not be made are tried again also without a pass.
    func settlePhoneZones() {
        guard !forgotten, slots.contains(where: \.settlesAsWhole) else { return }
        // Not by a stopped engine: another one may use the zone's folder by then.
        let makesPictures = hasActiveEngineForLiveDirectRead
        defer { if makesPictures { makeGuestPictures() } }
        for slot in slots where slot.settlesAsWhole && !slot.owesPhonePass && mayPassOver(slot) {
            if slot.phoneWriter?.hasPictureToTakeOut() == true || slot.phoneWriter?.hasPhotoToTakeBack() == true { slot.owesPhonePass = true }
        }
        guard slots.contains(where: { $0.settlesAsWhole && $0.owesPhonePass }) else { return }
        for slot in slots { noteReceivedTrips(slot) }
        let ready: [ZoneSlot] = slots.filter { (slot: ZoneSlot) -> Bool in
            slot.settlesAsWhole && slot.owesPhonePass && mayPassOver(slot)
        }
        guard !ready.isEmpty else { return }
        do {
            let records: [SyncRecord] = try allRecords()
            for slot in ready {
                store.withApplyCircleID(slot.kind.dailyCircleID) { slot.phoneWriter?.settleWholeZone(localRecords: records) }
            }
            try saveLibrary()
            for slot in ready {
                try slot.coordinator.flush()
                slot.troubles.savedHere(applied: false)
                // Started again, a stopped engine chooses the pictures then.
                slot.owesPhonePass = !makesPictures
                guard makesPictures else { continue }
                settleGuestPictures(in: slot, records: records)
                if let guest = slot.guest { chooseGuestPictures(for: slot, guest, photos: photosGoing(to: slot)) }
            }
        } catch {
            noteLocalFailure(error)
        }
        for slot in ready { mirrorPendingIntoEngine(for: slot) }
    }

    /// The photos the zone holds or is about to, as the pass just left them.
    private func photosGoing(to slot: ZoneSlot) -> Set<String> {
        let queue = slot.coordinator.pending
        let going: [SyncRecordKey] = slot.state.allBaseKeys() + queue.keys(for: .save)
        return Set(going.lazy.filter { (key: SyncRecordKey) -> Bool in
            key.type == .mediaItem && queue.pending(key)?.operation != .delete && slot.phoneWriter?.isPrivateHere(key) != true
        }.map(\.id))
    }

    private func mayPassOver(_ slot: ZoneSlot) -> Bool {
        guard let guest = slot.guest, slot.coordinator.zoneIsComplete, !slot.didEndShare else { return false }
        return !slot.isShut && !slot.owesRead && guest.knowsOthersTrips && !mayMissLedger && hasReadableLedger(guest)
    }

    /// A photo moved, deleted or put back on another device comes through the
    /// own zone; what others see of it follows with the next whole pass.
    func noteOwnZoneChanged() {
        for slot in slots where slot.settlesAsWhole { slot.owesPhonePass = true }
    }

    /// The iPhone's own zone leaves out chapters of people this person is a
    /// guest of. Which those are may come after the last catch-up.
    func catchUpOwnZoneOnPhone() {
        guard guestBoard != nil, tripsFromHosts != nil,
              let own = slots.first(where: { $0.kind == .own }), own.phoneWriter != nil, own.owesPhonePass else { return }
        phoneCatchUp(for: own)
    }

    /// The iPhone hands its own zone every ledger that says something else
    /// than the zone does. This person's other devices learn of a guest there,
    /// and a guest zone opens only once it is there.
    func sendGuestLedgersFromPhone() {
        guard scope == .privateDatabase, let own = slots.first(where: { $0.kind == .own }), let writer = own.phoneWriter else { return }
        var changed = Set<SyncRecordKey>()
        for (id, ledger) in CrossDeviceSyncKeys.allGuestLedgers(from: store.context.container) {
            guard let ledger else { continue }
            let key = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.syncedDecisionRecordID(forKey: GuestZone.decisionKey(for: id)))
            let sent: SyncRecord? = own.state.base(for: key)
            if sent.flatMap({ SyncMerger.decodeGuestLedger($0.string("memberPersonIDs")) }) != ledger { changed.insert(key) }
        }
        if !changed.isEmpty { writer.saved(changed, deleted: []) }
    }

    /// An invited person's iPhone leaves making the own zone to a Mac, but
    /// not once they share with others themselves: without that zone their
    /// guests could never be let in.
    func leavesOwnZoneToMac(_ slot: ZoneSlot) -> Bool {
        slot.isPartner && (scope != .privateDatabase || CrossDeviceSyncKeys.allGuestLedgers(from: store.context.container).isEmpty)
    }

    /// Fetches the previews of this person's photos in these chapters that
    /// are not on this iPhone. False when the engine stopped meanwhile.
    func fetchMissingPreviews(
        in tripIDs: Set<String>, _ records: [SyncRecord], with fetch: @escaping @Sendable (String) async -> URL?
    ) async -> (goesOn: Bool, found: Bool) {
        let missing: [String] = records.compactMap { (photo: SyncRecord) -> String? in
            guard photo.type == .mediaItem, photo.fields["deletedAt"] == nil,
                  accounts.role(of: photo.string("ownerAccountID")) == .me,
                  let trip = photo.string("tripID"), tripIDs.contains(trip),
                  !SharedPreviewFiles.isNonEmptyFile(at: previews.url(mediaID: photo.id)) else { return nil }
            return photo.id
        }.sorted()
        var found = Set<String>()
        for start in stride(from: 0, to: missing.count, by: 4) {
            guard !forgotten else { return (false, false) }
            let slice = missing[start..<min(start + 4, missing.count)]
            let done: [String] = await withTaskGroup(of: String?.self) { group in
                for id in slice {
                    group.addTask {
                        guard let url = await fetch(id), SharedPreviewFiles.isNonEmptyFile(at: url) else { return nil }
                        return id
                    }
                }
                var ids: [String] = []
                for await id in group { if let id { ids.append(id) } }
                return ids
            }
            found.formUnion(done)
        }
        guard !forgotten else { return (false, false) }
        if !found.isEmpty { store.refreshPreviews(mediaIDs: found) }
        return (true, !found.isEmpty)
    }
}
