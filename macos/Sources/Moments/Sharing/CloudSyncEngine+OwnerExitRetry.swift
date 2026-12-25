// high-risk: sharing: verifies owner exits before removing records from the shared zone
import CloudKit
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// ``verifyOwnerExits()`` reads what is about to leave the share. The
    /// partner's phone takes nothing out by scope, so it reads nothing.
    static func readsRemovals(_ kind: ZoneSlotKind, _ scope: SyncDatabaseScope, isPhone: Bool) -> Bool {
        if case .guest = kind { return true }
        return kind == .partnerShared && (scope == .privateDatabase || !isPhone)
    }

    /// Unlike incremental pages, this read also finds a replacement whose
    /// fetch token advanced before the owner changed the selection.
    func verifyOwnerExits() async {
        if let sharedSlot, !sharedSlot.waitsForGuests { await verifyOwnerExits(in: sharedSlot) }
        for slot in slots {
            guard slot.guest != nil, !slot.isShut, !slot.owesRead else { continue }
            await verifyOwnerExits(in: slot)
        }
    }

    private func verifyOwnerExits(in slot: ZoneSlot) async {
        guard slotsByZoneID[slot.zoneID] === slot, slot.coordinator.readsBeforeRemoving,
              !slot.coordinator.unresolvedExitReads().isEmpty else { return }
        guard canRunDirectRead, slot.formats?.needsUpdate != true, !slot.state.isZonePendingDeletion,
              slot.directReadGate.isReady(now: directReadNow()),
              !isDailyCirclesEnabled || directReadSharedGate.isReady(now: directReadNow()) else {
            scheduleOwnerExitRetry(for: slot)
            return
        }
        let reads = slot.coordinator.unresolvedExitReads().filter { slot.inFlight[$0.recordName] == nil }
        var stopRetrying = false
        let startEngine = engine
        let generation = engineGeneration
        let leaving: Set<SyncRecordKey> = Set(slot.coordinator.pending.keys(for: .delete))
        let groups: [(reads: [SyncCoordinator.ExitRead], keys: [String]?)] = [
            (reads.filter { !leaving.contains($0.key) }, nil),
            (reads.filter { leaving.contains($0.key) }, Self.removalReadKeys)
        ]
        let passes: [(batch: [SyncCoordinator.ExitRead], keys: [String]?)] = groups.flatMap { group in
            stride(from: 0, to: group.reads.count, by: 100).map { start in
                (Array(group.reads[start...].prefix(100)), group.keys)
            }
        }
        for (batch, keys) in passes {
            let ids = batch.map { CKRecord.ID(recordName: $0.recordName, zoneID: slot.zoneID) }
            let batches = (fetchedBatches, sentBatches)
            let results: [CKRecord.ID: Result<CKRecord, Error>]
            do {
                results = try await readExits(ids, keys: keys)
            } catch {
                guard engineGeneration == generation, slotsByZoneID[slot.zoneID] === slot else { return }
                stopRetrying = shouldStopOwnerExitRetry(after: error, slot: slot)
                for read in batch { noteRefusedExitRead(read, error: error, slot: slot) }
                mirrorPendingIntoEngine(for: slot)
                break
            }
            guard canContinueDirectRead(engineAtStart: startEngine, generationAtStart: generation),
                  slotsByZoneID[slot.zoneID] === slot, batches == (fetchedBatches, sentBatches),
                  slot.formats?.needsUpdate != true, !slot.state.isZonePendingDeletion else {
                // A fetch overlapping this pass must not take the fired timer with it.
                if engineGeneration == generation, slotsByZoneID[slot.zoneID] === slot {
                    scheduleOwnerExitRetry(for: slot)
                }
                return
            }
            for (read, id) in zip(batch, ids) {
                guard slot.inFlight[read.recordName] == nil else { continue }
                guard let result = results[id] else {
                    slot.coordinator.exitReadRefused(read)
                    continue
                }
                switch result {
                case .success(let ckRecord):
                    guard ckRecord.recordID == id, isReadable(ckRecord, in: slot),
                          let record = CloudKitRecordCoding.syncRecord(
                            from: ckRecord, expectedSpace: slot.space, storeAsset: { url, _, _ in
                                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                                return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count,
                                                    pixelWidth: 0, pixelHeight: 0)
                            }), inboundRecordMatchesSlot(record, slot: slot) else {
                        slot.coordinator.exitReadRefused(read)
                        continue
                    }
                    slot.coordinator.verifiedExit(read, record: record,
                        systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord),
                        recordChangeTag: isScaleEnabled ? ckRecord.recordChangeTag : nil)
                case .failure(let error):
                    if (error as? CKError)?.code == .unknownItem {
                        slot.coordinator.verifiedExit(read, record: nil, systemFields: nil)
                    } else if shouldStopOwnerExitRetry(after: error, slot: slot) {
                        stopRetrying = true
                    } else {
                        noteRefusedExitRead(read, error: error, slot: slot)
                    }
                }
            }
            if saveLocal() { mirrorPendingIntoEngine(for: slot) }
            if stopRetrying { break }
        }
        if stopRetrying {
            if slot.guest == nil { cancelOwnerExitRetry(resetBackoff: false) }
            return
        }
        // Count an attempted pass once, including missing or rejected results.
        // Scheduling resets the backoff when the unresolved keys change or disappear.
        if !reads.isEmpty, slot.guest == nil { ownerExitRetryFailures += 1 }
        scheduleOwnerExitRetry(for: slot)
    }

    /// Every field but the files. Previews are 300 to 600 KB each, and a
    /// whole trip is read before it leaves: downloading them would hold it in
    /// the share for minutes, or for good on a slow connection.
    private static let removalReadKeys: [String] = Array(Set(SyncRecordType.allCases.flatMap { (type: SyncRecordType) -> [String] in
        type.spec.fields.filter { $0.kind != .asset }.map(\.name)
    } + [SyncSchema.idField, SyncSchema.formatField]))

    private func readExits(_ ids: [CKRecord.ID], keys: [String]?) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        guard let keys, let database else { return try await readRecords(ids) }
        return try await database.records(for: ids, desiredKeys: keys)
    }

    /// Offline, busy or signed out, a removal could not go out either: it
    /// waits. Any other answer counts towards sending it unread.
    private func noteRefusedExitRead(_ read: SyncCoordinator.ExitRead, error: Error, slot: ZoneSlot) {
        if error is CancellationError || (error as? CKError)?.code == .operationCancelled { return }
        if let trouble = SyncTrouble.of(error), trouble.clearsItself || trouble == .signedOut { return }
        slot.coordinator.exitReadRefused(read)
    }

    private func shouldStopOwnerExitRetry(after error: Error, slot: ZoneSlot) -> Bool {
        if let ckError = error as? CKError {
            let retryAfter = (ckError.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
            if ckError.code == .requestRateLimited || ckError.code == .zoneBusy || retryAfter != nil {
                let wait = max(15, retryAfter ?? 30)
                slot.directReadGate.wait(wait, now: directReadNow())
                if slot.guest == nil { ownerExitRetryAfter = max(ownerExitRetryAfter ?? .distantPast, directReadNow().addingTimeInterval(wait)) }
            }
            // Removals wait for these reads, so offline goes on trying: nothing
            // else starts them again once the Mac is back online.
            if ckError.code == .networkUnavailable { return !slot.coordinator.removalsWaitForReads }
            return ckError.code == .notAuthenticated
        }
        return false
    }

    func scheduleOwnerExitRetry(for slot: ZoneSlot) {
        // The next pass over a guest zone reads again (``ZoneSlot/guestIsBehind``).
        guard slot.guest == nil, slot.coordinator.readsBeforeRemoving, !forgotten else { return }
        let unresolved = slot.coordinator.unresolvedExitReads()
        guard !unresolved.isEmpty else {
            cancelOwnerExitRetry(resetBackoff: true)
            return
        }
        // An upload in flight cannot be read yet, so it counts as new once it ends.
        let keys = Set(unresolved.map(\.recordName).filter { slot.inFlight[$0] == nil })
        if keys != ownerExitRetryKeys {
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
            ownerExitRetryKeys = keys
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
        }
        guard ownerExitRetry == nil else { return }
        let delay = ownerExitRetryDelay(for: slot)
        let generation = engineGeneration
        ownerExitRetryGeneration = generation
        ownerExitRetry = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            await self.ownerExitRetryFired(generation: generation)
        }
    }

    private func ownerExitRetryDelay(for slot: ZoneSlot) -> TimeInterval {
        let now = directReadNow()
        let deadline = max(slot.directReadGate.notBefore, directReadSharedGate.notBefore)
        // The phone may be put away right after unsharing: read at once, or
        // as soon as the gates open. Not while a fetch runs or everything
        // left is on its way up: nothing could be read, over and over.
        let readsAtOnce = slot.phonePushOnly && ownerExitRetryFailures == 0 && canRunDirectRead && !ownerExitRetryKeys.isEmpty
        let backoff = readsAtOnce ? 0 : min(900.0, 15.0 * pow(2.0, Double(min(ownerExitRetryFailures, 6))))
        let retryDeadline = max(deadline, ownerExitRetryAfter ?? .distantPast)
        return max(backoff, retryDeadline.timeIntervalSince(now))
    }

    func cancelOwnerExitRetry(resetBackoff: Bool) {
        ownerExitRetry?.cancel()
        ownerExitRetry = nil
        if resetBackoff {
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
            ownerExitRetryKeys = []
        }
    }

    private func ownerExitRetryFired(generation: UInt64) async {
        // A fetch in progress is not checked here: verifyOwnerExits() reschedules.
        guard ownerExitRetryGeneration == generation,
              engineGeneration == generation, !forgotten,
              let slot = sharedSlot, slot.coordinator.readsBeforeRemoving,
              !slot.state.isZonePendingDeletion, slot.formats?.needsUpdate != true,
              !slot.coordinator.unresolvedExitReads().isEmpty else {
            ownerExitRetry = nil
            return
        }
        ownerExitRetry = nil
        await verifyOwnerExits()
        // The engine may already know these removals from a send that failed
        // and was not asked for again, so adding them schedules nothing.
        guard engineGeneration == generation, !forgotten, let engine,
              !slot.coordinator.pending.keys(for: .delete).isEmpty, !slot.coordinator.removalsWaitForReads else { return }
        try? await Self.outsideDelegateCallbacks { try await engine.sendChanges() }
    }

    #if DEBUG
    func testScheduleOwnerExitRetry() -> Bool {
        guard let sharedSlot else { return false }
        scheduleOwnerExitRetry(for: sharedSlot)
        return ownerExitRetry != nil
    }

    func testRunOwnerExitRetryNow() async {
        ownerExitRetry?.cancel()
        await ownerExitRetryFired(generation: ownerExitRetryGeneration)
    }

    func testEndOwnerExitUpload(_ recordName: String) {
        sharedSlot?.inFlight[recordName] = nil
    }

    /// Answers the reads that removals wait for as if the zone still held
    /// what this device last knew.
    func testConfirmRemovals() {
        guard let coordinator = sharedSlot?.coordinator else { return }
        for read in coordinator.unresolvedExitReads() {
            guard let known = coordinator.state.baseEntry(for: read.key) else { continue }
            coordinator.verifiedExit(read, record: coordinator.accounts.toWire(known.record), systemFields: known.systemFields)
        }
    }

    func testOwnerExitRetryState() -> (scheduled: Bool, failures: Int, delay: TimeInterval) {
        (ownerExitRetry != nil, ownerExitRetryFailures, sharedSlot.map { ownerExitRetryDelay(for: $0) } ?? 0)
    }
    #endif
}
