// high-risk: sharing: reads the library's zones again before words from them may go to friends
import CloudKit
import MomentsCore

/// The library's side of ``FriendWordsRead``. It asks iCloud itself, whatever
/// was fetched before, and changes nothing but what a normal read brings in.
extension CloudSyncEngine {
    /// What a zone holds that this device has not taken in.
    struct ZoneNews: Sendable {
        var modifications: [CKRecord] = []
        var deletions: [(id: CKRecord.ID, type: CKRecord.RecordType)] = []
        var missed = false
    }

    /// Nil when there is no token to go on from.
    typealias ZoneNewsReader = @Sendable (CKRecordZone.ID) async throws -> ZoneNews?

    /// The zones of this engine that hold the library, for these records. If
    /// something in them is new, it is taken in first and they are asked once
    /// more. A read that is not possible now leaves the zone incomplete.
    func readForFriendWords(_ keys: Set<SyncRecordKey>, news: ZoneNewsReader? = nil) async -> [FriendWordsRead.Zone] {
        let zones = await askForFriendWords(keys, news: news)
        guard !Task.isCancelled, zones.contains(where: { !$0.isComplete }) else { return zones }
        _ = await readZoneDirectly()
        return await askForFriendWords(keys, news: news)
    }

    /// Whether this library has all that the shared zone holds, before that
    /// zone ends. iCloud lists the whole zone for it: an ordinary read goes on
    /// from the last one and would not say what that one missed.
    func holdsTheWholeSharedZone(news: ZoneNewsReader? = nil) async -> Bool {
        for _ in 0..<3 {
            guard let slot = sharedSlot, !Task.isCancelled else { return false }
            slot.directReadToken.remove()
            slot.directReadGate.reset()
            _ = await readZoneDirectly()
            // A sync that ran meanwhile overtakes the listing: once more.
            guard await ask(slot, for: [], news: news).isComplete else { continue }
            return !libraryOwesASave
        }
        return false
    }

    private func askForFriendWords(_ keys: Set<SyncRecordKey>, news: ZoneNewsReader?) async -> [FriendWordsRead.Zone] {
        var zones: [FriendWordsRead.Zone] = []
        for slot in slots where slot.kind == .own || slot.kind == .partnerShared {
            zones.append(await ask(slot, for: keys, news: news))
        }
        return zones
    }

    private func ask(_ slot: ZoneSlot, for keys: Set<SyncRecordKey>, news: ZoneNewsReader?) async -> FriendWordsRead.Zone {
        let before = (engine, engineGeneration)
        func isReadToTheEnd() -> Bool {
            isSameDirectReadEngine(engineAtStart: before.0, generationAtStart: before.1)
                && !forgotten && slotsByZoneID[slot.zoneID] === slot
                && slot.coordinator.zoneIsComplete && !slot.coordinator.hasUnsettledDrops && !slot.readsTheWholeZone
                && slot.formats?.needsUpdate != true && missedRecords(of: slot) == []
        }
        let nothing = FriendWordsRead.Zone(isOwn: slot.kind == .own, isComplete: false)
        guard isReadToTheEnd() else { return nothing }
        do {
            var answers: [SyncRecordKey: FriendWordsRead.Answer] = [:]
            var names: [CKRecord.ID: SyncRecordKey] = [:]
            for key in keys {
                guard let name = slot.state.baseRecordName(for: key) else { continue }
                names[CKRecord.ID(recordName: name, zoneID: slot.zoneID)] = key
                answers[key] = .unread
            }
            let ids = Array(names.keys)
            for start in stride(from: 0, to: ids.count, by: 200) {
                for (id, result) in try await readSystemFields(Array(ids[start..<min(start + 200, ids.count)])) {
                    guard let key = names[id] else { continue }
                    switch result {
                    case .success(let record): answers[key] = isKnownAsIs(record, in: slot) ? .same : .changed
                    case .failure(let error): answers[key] = (error as? CKError)?.code == .unknownItem ? .gone : .unread
                    }
                }
            }
            // Last, so that it also covers the time the questions took.
            let answer: ZoneNews? = if let news { try await news(slot.zoneID) } else { try await changesSinceLastRead(of: slot) }
            guard let found = answer else { return nothing }
            let isNew = found.missed
                || found.modifications.contains { !isNoNews($0, in: slot) }
                || found.deletions.contains { isNews($0, in: slot) }
            return slot.coordinator.friendWordsZone(
                keys, answers: answers, isComplete: !isNew && isReadToTheEnd() && !Task.isCancelled
            )
        } catch {
            return nothing
        }
    }

    /// The share and this device's own entry in the device list say nothing
    /// about words.
    private func isNoNews(_ record: CKRecord, in slot: ZoneSlot) -> Bool {
        record is CKShare || record.recordID.recordName == slot.formats?.ownRecordName || isKnownAsIs(record, in: slot)
    }

    private func isNews(_ deletion: (id: CKRecord.ID, type: CKRecord.RecordType), in slot: ZoneSlot) -> Bool {
        guard !isOwnDeleteUnderWay(deletion, in: slot),
              let type = SyncWireNames.decode(recordTypeName: deletion.type, in: slot.space),
              let key = slot.coordinator.localKey(type: type, recordName: deletion.id.recordName) else { return false }
        return slot.state.hasBase(for: key)
    }

    /// From the token of the last read, which is saved only after everything
    /// before it was taken in. The token stays where it is.
    private func changesSinceLastRead(of slot: ZoneSlot) async throws -> ZoneNews? {
        guard let database, var token = slot.directReadToken.load() else { return nil }
        var news = ZoneNews()
        while true {
            let page = try await ZoneDirectRead.page(in: database, zoneID: slot.zoneID, since: token, desiredKeys: [])
            news.modifications += page.modifications
            news.deletions += page.deletions
            if !page.missed.isEmpty { news.missed = true }
            guard page.moreComing else { return news }
            token = page.token
        }
    }

    private func readSystemFields(_ ids: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        guard let database else { return try await readRecords(ids) }
        return try await database.records(for: ids, desiredKeys: [])
    }
}
