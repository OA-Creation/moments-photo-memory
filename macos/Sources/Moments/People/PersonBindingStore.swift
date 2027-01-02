import Foundation
import MomentsCore
import SwiftData

/// Persists local person-to-recipient bindings in `LocalDecision` under
/// `moments.people.recipientBindings`. Gated behind `DailyCirclesFlag` (off by default).
///
/// Privacy: stores only opaque `personID`, recipient target, partner-only `autoSend`,
/// and timestamp. Face embeddings never enter this store and `personID` is never logged.
enum PersonBindingStore {
    static let key = PeopleDecisionKeys.recipientBindings

    /// Active bindings exposed to runtime features. Returns empty while `DailyCirclesFlag` is off.
    static func activeBindings(
        _ defaults: any DecisionStore = LibraryDecisions.shared,
        dailyCirclesEnabled: Bool = DailyCirclesFlag.isEnabled
    ) -> PersonRecipientBindings {
        guard dailyCirclesEnabled else { return PersonRecipientBindings() }
        return bindings(defaults)
    }

    static func bindings(_ defaults: any DecisionStore = LibraryDecisions.shared) -> PersonRecipientBindings {
        guard let data = defaults.data(forKey: key) else { return PersonRecipientBindings() }
        return decodePayload(data)
    }

    static func save(_ bindings: PersonRecipientBindings, defaults: any DecisionStore = LibraryDecisions.shared) {
        guard !bindings.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = encodePayload(bindings) else { return }
        defaults.set(data, forKey: key)
    }

    @discardableResult
    static func setBinding(
        for personID: String,
        target: PersonRecipientTarget,
        autoSend: Bool = false,
        relations: PersonRelations? = nil,
        defaults: any DecisionStore = LibraryDecisions.shared,
        now: Date = .now
    ) throws -> PersonRecipientBindings {
        let resolved = relations ?? PeopleRelationStore.relations(defaults)
        let updated = try bindings(defaults).setting(
            target,
            autoSend: autoSend,
            for: personID,
            relation: resolved.relation(of: personID),
            updatedAt: now
        )
        save(updated, defaults: defaults)
        return updated
    }

    @discardableResult
    static func removeBinding(for personID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> PersonRecipientBindings {
        let before = bindings(defaults)
        let after = before.removing(personID: personID)
        if after != before { save(after, defaults: defaults) }
        return after
    }

    @discardableResult
    static func removePartnerBindings(defaults: any DecisionStore = LibraryDecisions.shared) -> PersonRecipientBindings {
        let before = bindings(defaults)
        let after = before.removingPartner()
        if after != before { save(after, defaults: defaults) }
        return after
    }

    @discardableResult
    static func removeBindings(forCircleID circleID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> PersonRecipientBindings {
        let before = bindings(defaults)
        let after = before.removingCircle(circleID)
        if after != before { save(after, defaults: defaults) }
        return after
    }

    /// Reads bindings directly from `LocalDecision` in `context` without touching `LibraryDecisions.shared`.
    static func bindings(in context: ModelContext) -> PersonRecipientBindings {
        let targetKey = key
        var descriptor = FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == targetKey })
        descriptor.fetchLimit = 1
        guard let row = (try? context.fetch(descriptor))?.first,
              let data = LibraryDecisions.decode(row.value) as? Data else {
            return PersonRecipientBindings()
        }
        return decodePayload(data)
    }

    /// Writes `bindings` directly into `LocalDecision` in `context` (caller saves `context`).
    /// `byHand`: the person changed them, not a share or group that ended.
    static func write(_ bindings: PersonRecipientBindings, byHand: Bool = false, in context: ModelContext, now: Date = .now) {
        let targetKey = key
        let rows = (try? context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == targetKey }))) ?? []
        if bindings.isEmpty {
            for row in rows {
                if byHand { context.deleteByHand(row, now: now) } else { context.delete(row) }
            }
            return
        }
        guard let payload = encodePayload(bindings),
              let encoded = LibraryDecisions.encode(payload) else { return }
        if let existing = rows.first {
            existing.value = encoded
            existing.updatedAt = now
            for extra in rows.dropFirst() { context.delete(extra) }
        } else {
            context.insert(LocalDecision(key: targetKey, value: encoded, updatedAt: now))
        }
    }

    @discardableResult
    static func removePartnerBindings(in context: ModelContext, now: Date = .now) -> (updated: PersonRecipientBindings, changed: Bool) {
        let before = bindings(in: context)
        let after = before.removingPartner()
        guard after != before else { return (before, false) }
        write(after, in: context, now: now)
        return (after, true)
    }

    @discardableResult
    static func removeCircleBindings(circleID: String, in context: ModelContext, now: Date = .now) -> (updated: PersonRecipientBindings, changed: Bool) {
        let before = bindings(in: context)
        let after = before.removingCircle(circleID)
        guard after != before else { return (before, false) }
        write(after, in: context, now: now)
        return (after, true)
    }

    /// Updates only `recipientBindings` in `LibraryDecisions.shared` (no full-table scan,
    /// clears any stale dirty entry for that key) and optionally posts `.libraryDecisionChanged`.
    @MainActor
    static func syncInMemoryCache(
        _ bindings: PersonRecipientBindings,
        container: ModelContainer? = nil,
        postNotification: Bool
    ) {
        let value: Any? = bindings.isEmpty ? nil : encodePayload(bindings)
        LibraryDecisions.shared.applyPersistedValue(
            value,
            forKey: key,
            container: container,
            postNotification: postNotification
        )
    }

    /// Refreshes only `recipientBindings` in `LibraryDecisions.shared` without scanning
    /// unrelated `LocalDecision` rows and broadcasts `.libraryDecisionChanged`.
    @MainActor
    static func notifyBindingsChangedInStore(
        _ bindings: PersonRecipientBindings? = nil,
        container: ModelContainer? = nil
    ) {
        if let bindings {
            syncInMemoryCache(bindings, container: container, postNotification: true)
        } else {
            LibraryDecisions.shared.reloadKeyFromStore(key, postNotification: true)
        }
    }

    @discardableResult
    static func merge(
        sourceID: String,
        into targetID: String,
        relations: PersonRelations? = nil,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> PersonRecipientBindings {
        let resolved = relations ?? PeopleRelationStore.relations(defaults)
        let before = bindings(defaults)
        let after = before.merging(sourceID: sourceID, into: targetID, relations: resolved)
        if after != before { save(after, defaults: defaults) }
        return after
    }

    @discardableResult
    static func reconcile(
        existingPersonIDs: Set<String>? = nil,
        relations: PersonRelations? = nil,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> Bool {
        let resolved = relations ?? PeopleRelationStore.relations(defaults)
        let before = bindings(defaults)
        let after = before.reconciling(relations: resolved, existingPersonIDs: existingPersonIDs)
        guard after != before else { return false }
        save(after, defaults: defaults)
        return true
    }

    /// Deterministic JSON encoding shared by local `LocalDecision` and S2's encrypted `moments-own` sync.
    static func encodePayload(_ bindings: PersonRecipientBindings) -> Data? {
        bindings.encodeJSONData()
    }

    static func decodePayload(_ data: Data) -> PersonRecipientBindings {
        PersonRecipientBindings.decodeJSON(data)
    }
}
