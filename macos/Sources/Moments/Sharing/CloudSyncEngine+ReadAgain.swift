// high-risk: sharing: after an update, reads again what the version before skipped
import CloudKit
import Foundation
import MomentsCore

extension CloudSyncEngine {
    /// After an update that reads more of some records
    /// (``SyncDeviceRegistry/understandsMore``): reads those this device knows
    /// once more, although they have not changed in the zone. What it does not
    /// know yet, the listing asks for by itself. Each part is in the library
    /// before it counts, so a pass that is stopped goes on from there.
    ///
    /// Nothing is ever taken out here: a record that is gone is left to the
    /// fetch that brings its deletion.
    ///
    /// True when something was read, nil when the zone or the engine changed
    /// meanwhile: the next pass goes on.
    func readAgain(_ listed: [CKRecord], present: Set<String>, in slot: ZoneSlot) async throws -> Bool? {
        guard let formats = slot.formats, formats.understandsMore else { return false }
        // The token is past what was skipped. Until this listing is complete,
        // the next read lists the zone too.
        slot.directReadToken.remove()
        for name in present.subtracting(listed.map(\.recordID.recordName)) {
            forgetVersion(ofRecordNamed: name, in: slot)
        }
        let waiting: [CKRecord.ID] = listed.filter { record in
            guard let type = SyncWireNames.decode(recordTypeName: record.recordType, in: slot.space),
                  formats.mustReadAgain(type, recordName: record.recordID.recordName),
                  let key = slot.coordinator.localKey(type: type, recordName: record.recordID.recordName) else { return false }
            return slot.state.hasBase(for: key)
        }.map(\.recordID).sorted { $0.recordName < $1.recordName }
        for start in stride(from: 0, to: waiting.count, by: 200) {
            let ids = Array(waiting[start..<min(start + 200, waiting.count)])
            let engineBefore = engine
            let before = (engineGeneration, fetchedBatches, sentBatches)
            let results = try await readRecords(ids)
            guard isSameDirectReadEngine(engineAtStart: engineBefore, generationAtStart: before.0),
                  hasActiveEngineForLiveDirectRead, !engineFetching, slotsByZoneID[slot.zoneID] === slot,
                  before.1 == fetchedBatches, before.2 == sentBatches else { return nil }
            var found: [CKRecord] = []
            var failed: [(name: String, error: Error?)] = []
            for id in ids {
                switch results[id] {
                case .success(let record)?:
                    found.append(record)
                case .failure(let error)?:
                    if (error as? CKError)?.code != .unknownItem { failed.append((id.recordName, error)) }
                case nil:
                    failed.append((id.recordName, nil))
                }
            }
            // None came: iCloud is not answering, so the pass stops here. One
            // that alone cannot be read must not hold up all the others.
            if found.isEmpty, failed.count > 1, let error = failed.lazy.compactMap({ $0.error }).first { throw error }
            for failure in failed { forgetVersion(ofRecordNamed: failure.name, in: slot) }
            guard applyFetched(modifications: found, deletions: []) else { throw DirectReadApplyRetry() }
            formats.didReadAgain(upTo: ids[ids.count - 1].recordName)
            guard saveLocal() else { throw DirectReadApplyRetry() }
        }
        return !waiting.isEmpty
    }

    private func forgetVersion(ofRecordNamed name: String, in slot: ZoneSlot) {
        for type in SyncRecordType.allCases {
            guard let key = slot.coordinator.localKey(type: type, recordName: name) else { continue }
            slot.coordinator.forgetVersion(of: key)
        }
    }

    func isKnownAsIs(_ record: CKRecord, in slot: ZoneSlot) -> Bool {
        if slot.kind == .partnerShared, Self.isShare(recordType: record.recordType, zoneID: record.recordID.zoneID, of: slot.zoneID) {
            return false
        }
        if record.recordType == SyncSchema.deviceRecordType { return slot.formats == nil }
        guard let type = SyncWireNames.decode(recordTypeName: record.recordType, in: slot.space) else { return true }
        if !isCoupleRitualsEnabled {
            if type.isCoupleRitualType { return true }
            if slot.kind == .own, type == .peopleGroup,
               record.recordID.recordName == slot.capsuleOpenedIDsRecordName {
                return true
            }
        }
        if !isVoiceMemoriesEnabled && type.isVoiceMemoryType { return true }
        guard let key = slot.coordinator.localKey(type: type, recordName: record.recordID.recordName) else { return false }
        if !isCoupleRitualsEnabled && slot.kind == .own && SyncCoordinator.isCoupleRitualKey(key) { return true }
        if isScaleEnabled {
            guard slot.state.hasBase(for: key) else { return false }
            if let cachedTag = slot.state.baseChangeTag(for: key) {
                return cachedTag == record.recordChangeTag
            }
        }
        guard let fields = slot.state.baseEntry(for: key)?.systemFields,
              let tag = CloudKitRecordCoding.decodeSystemFields(fields)?.recordChangeTag else { return false }
        return tag == record.recordChangeTag
    }
}
