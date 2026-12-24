// high-risk: sharing: decides when this person's photos and words may enter the shared zone
import CloudKit
import Foundation
import MomentsCore

/// Where the pass now running stands with the own zone, and the timer that
/// asks for another pass while shared changes wait.
final class OwnZoneReadState {
    /// How often the own zone had been read when the pass began; nil between passes.
    var readsAtPassStart: Int?
    var task: Task<Void, Never>?
    var tries = 0
    /// On the invited person's devices, where each zone has its own engine:
    /// what the two tell each other. The pass over both is then kept there.
    var board: PlaceBoard?
}

extension CloudSyncEngine {
    /// Where this person's photo is, their own zone says: the shared zone's
    /// changes to it wait for that answer. Where one engine runs both
    /// zones they ask each other; on the invited person's devices each has an
    /// engine of its own, and they ask through ``setPlaceBoard(_:)``.
    ///
    /// An engine without a database (`live` false) runs only in tests. Most of
    /// those look at one zone's queue by itself, so there the zones are joined
    /// by ``testJoinOwnPlaces()`` or the launch argument, not by default.
    static func joinOwnPlaces(_ slots: [ZoneSlot], pass: OwnZoneReadState, live: Bool) {
        guard live || UserDefaults.standard.object(forKey: OwnZonePlaceFlag.defaultsKey) != nil else { return }
        joinOwnPlaces(slots, pass: pass, enabled: OwnZonePlaceFlag.isEnabled())
    }

    private static func joinOwnPlaces(_ slots: [ZoneSlot], pass: OwnZoneReadState, enabled: Bool) {
        guard let shared = slots.first(where: { $0.kind == .partnerShared })?.coordinator,
              let own = slots.first(where: { $0.kind == .own })?.coordinator else { return }
        SyncCoordinator.join(shared: shared, own: own, enabled: enabled)
        // Never when CloudKit's engine sends by itself: a photo made private
        // on another device would still count as shared here, and its words
        // would follow.
        shared.ownZoneUnreadInPass = enabled ? { [weak own, weak pass] in
            guard let own, let before = pass?.readsAtPassStart else { return true }
            return own.completedReads <= before
        } : nil
    }

    /// CloudKit's engine asks the server nothing without a push, so a pass with
    /// something to share reads the zones itself (``readZoneDirectly()``).
    var awaitsOwnZoneRead: Bool {
        // The own zone's engine reads for the shared zone in the other one.
        if let board = ownZoneRead.board, sharedSlot == nil { return board.shareAwaitsRead }
        guard let shared = sharedSlot?.coordinator, !shared.pending.isEmpty else { return false }
        return shared.ownZoneUnreadInPass?() == true
    }

    /// Joins this engine's zone to the one in the invited person's other engine.
    func setPlaceBoard(_ board: PlaceBoard) {
        ownZoneRead.board = board
        attachToPlaceBoard()
    }

    func attachToPlaceBoard() {
        guard let board = ownZoneRead.board else { return }
        for slot in slots { board.attach(slot.coordinator) }
        if let shared = sharedSlot?.coordinator { board.noteShare(waits: !shared.pending.isEmpty) }
    }

    /// The invited person's iPhone never makes the own zone, so it asks whether
    /// there is one, also on a first launch, and shares without it if not.
    func mayLackOwnZone(_ slot: ZoneSlot) -> Bool {
        ownZoneRead.board != nil && slot.kind == .own && slot.phonePushOnly && slot.isPartner
    }

    /// iCloud answered that the zone does not exist. While this iPhone still
    /// knows records of it, it was deleted: that is settled first.
    func noteZoneGone(_ slot: ZoneSlot) {
        guard mayLackOwnZone(slot), slot.state.allBaseKeys().isEmpty else { return }
        ownZoneRead.board?.noteOwnZoneMissing()
    }

    /// CloudKit's engine asks for a batch only when it was told of a change,
    /// and it is not told of one that waits. The own zone has been read by now,
    /// so what waited for it is told before the pass sends.
    func registerWhatTheReadLetGo() {
        guard let sharedSlot, sharedSlot.coordinator.ownZone != nil,
              !sharedSlot.coordinator.pending.isEmpty, !awaitsOwnZoneRead else { return }
        mirrorPendingIntoEngine(for: sharedSlot)
    }

    /// Whether what the own zone says decides what is shared.
    private var ownZoneDecides: Bool { ownZoneRead.board != nil || sharedSlot?.coordinator.ownZone != nil }

    /// A read reached the end of the zone. Not one that may have missed the
    /// choice of what is shared (`unread` nil), or a record for a newer app.
    func noteZoneRead(_ slot: ZoneSlot, unread: Set<SyncRecordKey>?) {
        guard let unread, slot.formats?.needsUpdate != true else { return }
        slot.coordinator.unreadPhotos = unread
        slot.coordinator.noteCompletedRead()
    }

    /// The own zone named a record it could not hand over, perhaps a photo
    /// made private on another device. A newer token would never bring it
    /// again, so there is none until a listing of the whole zone has read
    /// everything, also after a restart. That listing says which photo waits.
    func forgetTokenAfterAMiss(_ slot: ZoneSlot) {
        guard ownZoneDecides, slot.kind == .own else { return }
        slot.readMissedARecord = true
        slot.directReadToken.remove()
    }

    /// The photos behind the records a listing could not read. Only they wait
    /// then, so that one broken record does not stop all sharing: any other
    /// kind of record holds nothing, and a photo unknown here waits by itself,
    /// as the own zone has no version of it. Nil when it may be the choice of
    /// what is shared: everything waits for the next read.
    static func unreadPhotos(behind names: Set<String>, in slot: ZoneSlot) -> Set<SyncRecordKey>? {
        guard !names.isEmpty else { return [] }
        func name(_ type: SyncRecordType, _ id: String) -> String {
            slot.recordNameKey.map { OwnZoneRecordName.make(type: type, wireID: id, key: $0) } ?? SyncRecordName.make(type: type, id: id)
        }
        guard !names.contains(name(.peopleGroup, CrossDeviceSyncKeys.ownerSharingScopeRecordID)) else { return nil }
        // One the zone had dropped may be back in it.
        let dropped = slot.coordinator.droppedKeys.filter { $0.type == .mediaItem && names.contains(name(.mediaItem, $0.id)) }
        return dropped.union(names.compactMap { slot.coordinator.localKey(type: .mediaItem, recordName: $0) })
    }

    func beginOwnZonePass() {
        ownZoneRead.readsAtPassStart = slots.first { $0.kind == .own }?.coordinator.completedReads
    }

    func endOwnZonePass() {
        ownZoneRead.readsAtPassStart = nil
        scheduleOwnZoneRead()
    }

    /// A change saved here is followed by a pass, which reads the own zone.
    /// When that read fails, or comes too soon after the last one, another
    /// pass follows: soon at first, at most every fifteen minutes later. Until
    /// then the changes stay queued here and count as not sent yet.
    ///
    /// A read alone does not start the waits over: what is still queued after
    /// it waits for something else, a full iCloud say, and asking every few
    /// seconds would not end. Only an empty queue does, or a send of which
    /// iCloud took something: one it refused whole, being busy say, does not.
    func scheduleOwnZoneRead() {
        if let shared = sharedSlot?.coordinator { ownZoneRead.board?.noteShare(waits: !shared.pending.isEmpty) }
        // Of two engines, the one with the shared zone asks for the next pass.
        guard awaitsOwnZoneRead, !forgotten, ownZoneRead.board == nil || sharedSlot != nil else {
            let nothingLeft = sharedSlot?.coordinator.pending.isEmpty != false
            cancelOwnZoneRead(startingOver: nothingLeft || forgotten)
            return
        }
        guard ownZoneRead.task == nil else { return }
        let now = directReadNow()
        let own = slots.first { $0.kind == .own }?.directReadGate.notBefore ?? .distantPast
        let gate = max(own, directReadSharedGate.notBefore).timeIntervalSince(now)
        let delay = max(min(900, 5 * pow(3, Double(min(ownZoneRead.tries, 6)))), min(900, gate) + 0.5)
        ownZoneRead.task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.ownZoneReadIsDue()
        }
    }

    func ownZoneReadIsDue() {
        ownZoneRead.task?.cancel()
        ownZoneRead.task = nil
        guard awaitsOwnZoneRead, !forgotten else { return scheduleOwnZoneRead() }
        ownZoneRead.tries += 1
        // The pass asks for the next one if it does not help either.
        onTroubleRetry?()
    }

    private func cancelOwnZoneRead(startingOver: Bool) {
        ownZoneRead.task?.cancel()
        ownZoneRead.task = nil
        if startingOver { ownZoneRead.tries = 0 }
    }

    #if DEBUG
    func testJoinOwnPlaces() { Self.joinOwnPlaces(slots, pass: ownZoneRead, enabled: true) }
    func testOwnZoneReadIsScheduled() -> Bool { ownZoneRead.task != nil }
    func testOwnZoneReadTries() -> Int { ownZoneRead.tries }

    /// What a save that stays queued may be waiting for, for a test's message.
    func testOwnPlaceTrace() -> String {
        let shared = sharedSlot?.coordinator
        let own = slots.first { $0.kind == .own }?.coordinator
        let waiting: [String] = (shared?.pending.keys(for: .save) ?? []).map { key in
            let known = shared?.ownZone?.version(key)?.fields["tripID"]
            return "\(key.type)/\(key.id) ownZoneHasIt=\(shared?.ownZone?.version(key) != nil) trip=\(String(describing: known))"
        }
        return "joined=\(shared?.ownZone != nil) unread=\(String(describing: shared?.ownZoneUnreadInPass?()))"
            + " reads=\(shared?.ownZone?.completedReads() ?? -1) onlyPart=\(String(describing: shared?.ownZone?.knowsOnlyPart()))"
            + " sharedMaySend=\(String(describing: shared?.formats?.maySend)) ownMaySend=\(String(describing: own?.formats?.maySend))"
            + " ownQueue=\(own?.pending.count ?? -1) waiting=\(waiting)"
    }
    #endif
}
