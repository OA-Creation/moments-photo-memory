// high-risk: sharing: which deletions made by hand on the iPhone still have to reach iCloud
import Foundation
import MomentsCore
import SwiftData

/// A model the person can delete by hand on the iPhone.
protocol HandDeletable: PersistentModel {
    /// What sync calls the record, and what always goes with it.
    var handDeletionKeys: Set<SyncRecordKey> { get }
}

extension Memory: HandDeletable {
    var handDeletionKeys: Set<SyncRecordKey> {
        Set(revisions.map { SyncRecordKey(.memoryRevision, $0.id) }).union([SyncRecordKey(.memory, id)])
    }
}
extension MemoryRevision: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.memoryRevision, id)] } }
extension Comment: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.comment, id)] } }
extension CollectionMemory: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.collectionMemory, id)] } }
extension VoiceMemory: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.voiceMemory, id)] } }
extension TimeCapsule: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.timeCapsule, id)] } }
extension PhotoNote: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.photoNote, id)] } }
extension PlaceNote: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.placeNote, id)] } }
extension PlaceOverride: HandDeletable { var handDeletionKeys: Set<SyncRecordKey> { [SyncRecordKey(.placeOverride, id)] } }
extension LocalDecision: HandDeletable {
    var handDeletionKeys: Set<SyncRecordKey> {
        CrossDeviceSyncKeys.isSyncedDecisionKey(key) ? [CrossDeviceSyncKeys.syncedDecisionRecordKey(forKey: key)] : []
    }
}

extension ModelContext {
    /// Deletes what the person deleted by hand. On the iPhone the same save
    /// also notes it (``PhoneDeletion``): the Mac works a deletion out later,
    /// the iPhone never does. Everything the iPhone deletes for its person
    /// goes through here (`tests/test_phone_deletions.py`); what sync applies
    /// or a share's end clears never does.
    func deleteByHand<Model: HandDeletable>(_ model: Model, now: Date = .now) {
        #if os(iOS)
        PhoneDeletions.note(model.handDeletionKeys, at: now, in: self)
        #endif
        delete(model)
    }
}

/// The library's notes of deletions made by hand: one small `LocalDecision`
/// row each, which no zone ever gets and no page reads. Each pass hands them
/// to the zones and takes out those that every zone has in its saved queue.
enum PhoneDeletions {
    /// Marks the context that takes notes out: nothing in such a save is for sync.
    static let author = "moments.phone.deletions"

    static func note(_ keys: Set<SyncRecordKey>, at now: Date, in context: ModelContext) {
        guard let value = LibraryDecisions.encode(true) else { return }
        for key in keys {
            let name: String = PhoneDeletion.storedKey(key)
            var descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == name })
            descriptor.fetchLimit = 1
            if let earlier = (try? context.fetch(descriptor))?.first {
                earlier.updatedAt = now
            } else {
                context.insert(LocalDecision(key: name, value: value, updatedAt: now))
            }
        }
    }

    private static func rows(in context: ModelContext) throws -> [LocalDecision] {
        let prefix: String = PhoneDeletion.keyPrefix
        return try context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key.starts(with: prefix) }))
    }

    /// Empty also when the library can't be read: the next pass asks again.
    static func open(in container: ModelContainer) -> Set<PhoneDeletion> {
        do {
            let context = ModelContext(container)
            return Set(try rows(in: context).compactMap { PhoneDeletion(storedKey: $0.key, at: $0.updatedAt) })
        } catch {
            MomentsLog.error(.sharing, "phone-deletions-not-read", error: error)
            return []
        }
    }

    /// Takes `done` out. One noted again since then has a later time and stays.
    static func remove(_ done: Set<PhoneDeletion>, in container: ModelContainer) {
        guard !done.isEmpty else { return }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        context.author = author
        do {
            for row in try rows(in: context) {
                if let note = PhoneDeletion(storedKey: row.key, at: row.updatedAt), done.contains(note) { context.delete(row) }
            }
            if context.hasChanges { try context.save() }
        } catch {
            // They stay, and are handed over once more: that changes nothing.
            MomentsLog.error(.sharing, "phone-deletions-not-removed", error: error)
        }
    }
}

extension SyncLocalChanges {
    /// Without the notes among the rows `context` just saved. Any saved
    /// decision row makes the iPhone send all of its synced decisions.
    func withoutPhoneDeletions(in context: ModelContext) -> SyncLocalChanges {
        let name = String(describing: LocalDecision.self)
        var changes = self
        for id in saved where id.entityName == name {
            let row: LocalDecision? = context.registeredModel(for: id)
            if row?.key.hasPrefix(PhoneDeletion.keyPrefix) == true { changes.saved.remove(id) }
        }
        return changes
    }
}

extension CloudSyncEngine {
    /// Hands notes to the zones this engine syncs. A zone that can't take
    /// them now is not in the answer, and the notes wait for it.
    func takePhoneDeletions(_ notes: Set<PhoneDeletion>, sharedZoneReady: Bool = true) -> PhoneDeletion.Pass {
        let ready: [ZoneSlot] = slots.filter { slot in
            guard slot.phoneWriter != nil else { return false }
            switch slot.space {
            case .shared: return true
            // As in `phoneSyncPrepare`: the invited person's own zone waits for the shared one.
            case .own: return !slot.isPartner || (sharedZoneReady && (slot.sharedZoneReadyProvider?() ?? true))
            default: return false
            }
        }
        guard !notes.isEmpty, !forgotten, !ready.isEmpty else { return PhoneDeletion.Pass() }
        do {
            try saveLibrary()
            let pass = try PhoneDeletion.take(notes, isHere: { try isHere($0) }, writers: ready.compactMap(\.phoneWriter))
            for slot in ready { mirrorPendingIntoEngine(for: slot) }
            return pass
        } catch {
            MomentsLog.error(.sharing, "phone-deletions-not-handed-over", error: error)
            return PhoneDeletion.Pass()
        }
    }

    /// Of the records whose rows were deleted, those that are not in the
    /// library under the same name again: words typed anew before the pass.
    func gone(_ keys: Set<SyncRecordKey>) throws -> Set<SyncRecordKey> {
        try keys.filter { try !isHere($0) }
    }

    private func isHere(_ key: SyncRecordKey) throws -> Bool {
        try SyncModelCoding.record(for: key, in: store.context) != nil
    }
}
