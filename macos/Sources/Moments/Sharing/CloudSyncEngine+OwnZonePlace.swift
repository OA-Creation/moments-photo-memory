// high-risk: sharing: decides when this person's photos and words may enter the shared zone
import Foundation
import MomentsCore

/// Where the pass now running stands with the own zone, and the timer that
/// asks for another pass while shared changes wait.
final class OwnZoneReadState {
    /// How often the own zone had been read when the pass began; nil between passes.
    var readsAtPassStart: Int?
    var task: Task<Void, Never>?
    var tries = 0
}

extension CloudSyncEngine {
    /// Where this person's photo is, their own zone says: the shared zone's
    /// changes to it wait for that answer. Only where one engine runs both
    /// zones; on the invited person's devices each has an engine of its own.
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
        guard let shared = sharedSlot?.coordinator, !shared.pending.isEmpty else { return false }
        return shared.ownZoneUnreadInPass?() == true
    }

    /// CloudKit's engine asks for a batch only when it was told of a change,
    /// and it is not told of one that waits. The own zone has been read by now,
    /// so what waited for it is told before the pass sends.
    func registerWhatTheReadLetGo() {
        guard let sharedSlot, sharedSlot.coordinator.ownZone != nil,
              !sharedSlot.coordinator.pending.isEmpty, !awaitsOwnZoneRead else { return }
        mirrorPendingIntoEngine(for: sharedSlot)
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
    func scheduleOwnZoneRead() {
        guard awaitsOwnZoneRead, !forgotten, let own = slots.first(where: { $0.kind == .own }) else {
            cancelOwnZoneRead()
            return
        }
        guard ownZoneRead.task == nil else { return }
        let now = directReadNow()
        let gate = max(own.directReadGate.notBefore, directReadSharedGate.notBefore).timeIntervalSince(now)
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
        guard awaitsOwnZoneRead, !forgotten else { return cancelOwnZoneRead() }
        ownZoneRead.tries += 1
        // The pass asks for the next one if it does not help either.
        onTroubleRetry?()
    }

    func cancelOwnZoneRead() {
        ownZoneRead.task?.cancel()
        ownZoneRead.task = nil
        ownZoneRead.tries = 0
    }

    #if DEBUG
    func testJoinOwnPlaces() { Self.joinOwnPlaces(slots, pass: ownZoneRead, enabled: true) }
    func testOwnZoneReadIsScheduled() -> Bool { ownZoneRead.task != nil }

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
