// high-risk: sharing: verifies owner exits before removing records from the shared zone
import CloudKit
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// Unlike incremental pages, this read also finds a replacement whose
    /// fetch token advanced before the owner changed the selection.
    func verifyOwnerExits() async {
        guard scope == .privateDatabase, let slot = sharedSlot, !slot.phonePushOnly,
              !slot.coordinator.unresolvedExitReads().isEmpty else { return }
        guard canRunDirectRead, slot.formats?.needsUpdate != true, !slot.state.isZonePendingDeletion,
              slot.directReadGate.isReady(now: directReadNow()),
              !isDailyCirclesEnabled || directReadSharedGate.isReady(now: directReadNow()) else {
            scheduleOwnerExitRetry(for: slot)
            return
        }
        let reads = slot.coordinator.unresolvedExitReads().filter { slot.inFlight[$0.recordName] == nil }
        let startEngine = engine
        let generation = engineGeneration
        for start in stride(from: 0, to: reads.count, by: 100) {
            let batch = reads[start...].prefix(100)
            let ids = batch.map { CKRecord.ID(recordName: $0.recordName, zoneID: slot.zoneID) }
            let batches = (fetchedBatches, sentBatches)
            let results: [CKRecord.ID: Result<CKRecord, Error>]
            do {
                results = try await readRecords(ids)
            } catch {
                recordOwnerExitFailure(error, slot: slot)
                return
            }
            guard canContinueDirectRead(engineAtStart: startEngine, generationAtStart: generation),
                  slotsByZoneID[slot.zoneID] === slot, batches == (fetchedBatches, sentBatches),
                  slot.formats?.needsUpdate != true, !slot.state.isZonePendingDeletion else { return }
            for (read, id) in zip(batch, ids) {
                guard slot.inFlight[read.recordName] == nil, let result = results[id] else { continue }
                switch result {
                case .success(let ckRecord):
                    guard ckRecord.recordID == id, isReadable(ckRecord, in: slot),
                          let record = CloudKitRecordCoding.syncRecord(
                            from: ckRecord, expectedSpace: slot.space, storeAsset: { url, _, _ in
                                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                                return SyncAssetRef(sha256: SharedPreview.sha256(data), byteCount: data.count,
                                                    pixelWidth: 0, pixelHeight: 0)
                            }), inboundRecordMatchesSlot(record, slot: slot) else { continue }
                    slot.coordinator.verifiedExit(read, record: record,
                        systemFields: CloudKitRecordCoding.encodeSystemFields(ckRecord),
                        recordChangeTag: isScaleEnabled ? ckRecord.recordChangeTag : nil)
                case .failure(let error):
                    if (error as? CKError)?.code == .unknownItem {
                        slot.coordinator.verifiedExit(read, record: nil, systemFields: nil)
                    } else {
                        recordOwnerExitFailure(error, slot: slot)
                    }
                }
            }
            if saveLocal() { mirrorPendingIntoEngine(for: slot) }
        }
        if slot.coordinator.unresolvedExitReads().isEmpty {
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
            ownerExitRetryKeys = []
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
        } else {
            scheduleOwnerExitRetry(for: slot)
        }
    }

    private func recordOwnerExitFailure(_ error: Error, slot: ZoneSlot) {
        ownerExitRetryFailures += 1
        if let ckError = error as? CKError {
            let retryAfter = (ckError.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
            if ckError.code == .requestRateLimited || ckError.code == .zoneBusy || retryAfter != nil {
                let wait = max(15, retryAfter ?? 30)
                slot.directReadGate.wait(wait, now: directReadNow())
                ownerExitRetryAfter = max(ownerExitRetryAfter ?? .distantPast, directReadNow().addingTimeInterval(wait))
            }
            if ckError.code == .networkUnavailable || ckError.code == .notAuthenticated {
                ownerExitRetry?.cancel()
                ownerExitRetry = nil
                return
            }
        }
        scheduleOwnerExitRetry(for: slot)
    }

    func scheduleOwnerExitRetry(for slot: ZoneSlot) {
        guard scope == .privateDatabase, !slot.phonePushOnly, !forgotten else { return }
        let keys = Set(slot.coordinator.unresolvedExitReads().map(\.recordName))
        guard !keys.isEmpty else {
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
            ownerExitRetryKeys = []
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
            return
        }
        if keys != ownerExitRetryKeys {
            ownerExitRetry?.cancel()
            ownerExitRetry = nil
            ownerExitRetryKeys = keys
            ownerExitRetryFailures = 0
            ownerExitRetryAfter = nil
        }
        guard ownerExitRetry == nil else { return }
        let now = directReadNow()
        let deadline = max(slot.directReadGate.notBefore, directReadSharedGate.notBefore)
        let backoff = min(900.0, 15.0 * pow(2.0, Double(min(ownerExitRetryFailures, 6))))
        let retryDeadline = max(deadline, ownerExitRetryAfter ?? .distantPast)
        let delay = max(backoff, retryDeadline.timeIntervalSince(now))
        let generation = engineGeneration
        ownerExitRetryGeneration = generation
        ownerExitRetry = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            await self.ownerExitRetryFired(generation: generation)
        }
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
        guard ownerExitRetryGeneration == generation,
              engineGeneration == generation, !forgotten,
              canRunDirectRead,
              let slot = sharedSlot, !slot.phonePushOnly,
              !slot.state.isZonePendingDeletion, slot.formats?.needsUpdate != true,
              !slot.coordinator.unresolvedExitReads().isEmpty else {
            ownerExitRetry = nil
            return
        }
        ownerExitRetry = nil
        await verifyOwnerExits()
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

    func testOwnerExitRetryState() -> (scheduled: Bool, failures: Int, delay: TimeInterval) {
        let now = directReadNow()
        let gate = max(sharedSlot?.directReadGate.notBefore ?? .distantPast, directReadSharedGate.notBefore)
        let retry = ownerExitRetryAfter ?? .distantPast
        let backoff = min(900, 15 * pow(2, Double(min(ownerExitRetryFailures, 6))))
        return (ownerExitRetry != nil, ownerExitRetryFailures, max(backoff, max(gate, retry).timeIntervalSince(now)))
    }
    #endif
}
