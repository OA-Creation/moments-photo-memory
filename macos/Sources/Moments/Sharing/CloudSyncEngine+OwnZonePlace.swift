// high-risk: sharing: decides when this person's photos and words may enter the shared zone
import Foundation
import MomentsCore

/// The timer that asks for another pass while shared changes wait.
final class OwnZoneReadRetry {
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
    static func joinOwnPlaces(_ slots: [ZoneSlot], live: Bool) {
        guard live || UserDefaults.standard.object(forKey: OwnZonePlaceFlag.defaultsKey) != nil else { return }
        joinOwnPlaces(slots, enabled: OwnZonePlaceFlag.isEnabled())
    }

    private static func joinOwnPlaces(_ slots: [ZoneSlot], enabled: Bool) {
        guard let shared = slots.first(where: { $0.kind == .partnerShared }),
              let own = slots.first(where: { $0.kind == .own }) else { return }
        SyncCoordinator.join(shared: shared.coordinator, own: own.coordinator, enabled: enabled)
    }

    /// CloudKit's engine asks the server nothing without a push, so the next
    /// pass must read the zone itself (``readZoneDirectly()``).
    var awaitsOwnZoneRead: Bool { sharedSlot?.coordinator.awaitsOwnZoneRead == true }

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
    func testJoinOwnPlaces() { Self.joinOwnPlaces(slots, enabled: true) }
    func testOwnZoneReadIsScheduled() -> Bool { ownZoneRead.task != nil }
    #endif
}
