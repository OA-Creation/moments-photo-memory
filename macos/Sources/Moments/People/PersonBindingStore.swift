import Foundation
import MomentsCore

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
    static func removeBindings(forCircleID circleID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> PersonRecipientBindings {
        let before = bindings(defaults)
        let after = before.removingCircle(circleID)
        if after != before { save(after, defaults: defaults) }
        return after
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
        let sorted = bindings.values.values.sorted { $0.personID < $1.personID }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(sorted)
    }

    static func decodePayload(_ data: Data) -> PersonRecipientBindings {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let list = try? decoder.decode([PersonRecipientBinding].self, from: data) else {
            return PersonRecipientBindings()
        }
        return PersonRecipientBindings(list: list)
    }
}
