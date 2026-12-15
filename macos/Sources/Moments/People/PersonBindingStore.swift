import Foundation
import MomentsCore

/// Persists local person-to-recipient bindings in `LocalDecision` via
/// `DecisionStore` (`LibraryDecisions.shared`) under the key
/// `moments.people.recipientBindings` (shared with S2's encrypted `moments-own`
/// cross-device sync).
///
/// Privacy: stores only opaque `personID`, recipient target, partner-only
/// `autoSend` preference, and timestamp. Face embeddings never enter this
/// store, and no `personID` is ever written to logs or diagnostics.
enum PersonBindingStore {
    static let key = PeopleDecisionKeys.recipientBindings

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

    /// Sets or updates one person's recipient binding after validating against
    /// `relations` (defaults to `PeopleRelationStore.relations(defaults)`).
    ///
    /// - Throws: `PersonBindingValidationError.cannotBindSelf` if `personID`
    ///   has relation `.me`.
    /// - Note: `autoSend` is clamped to `false` unless the person's relation
    ///   role is `.partner` and `target == .partner`.
    @discardableResult
    static func setBinding(
        for personID: String,
        target: PersonRecipientTarget,
        autoSend: Bool = false,
        relations: PersonRelations? = nil,
        defaults: any DecisionStore = LibraryDecisions.shared,
        now: Date = .now
    ) throws -> PersonRecipientBindings {
        let resolvedRelations = relations ?? PeopleRelationStore.relations(defaults)
        let updated = try bindings(defaults).setting(
            target,
            autoSend: autoSend,
            for: personID,
            relation: resolvedRelations.relation(of: personID),
            updatedAt: now
        )
        save(updated, defaults: defaults)
        return updated
    }

    /// Removes the binding for `personID`.
    @discardableResult
    static func removeBinding(
        for personID: String,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> PersonRecipientBindings {
        let before = bindings(defaults)
        let after = before.removing(personID: personID)
        if after != before { save(after, defaults: defaults) }
        return after
    }

    /// Removes every binding targeting `circleID` (e.g. after leaving a circle).
    @discardableResult
    static func removeBindings(
        forCircleID circleID: String,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> PersonRecipientBindings {
        let before = bindings(defaults)
        let after = before.removingCircle(circleID)
        if after != before { save(after, defaults: defaults) }
        return after
    }

    /// Moves a binding when two people are merged.
    @discardableResult
    static func merge(
        sourceID: String,
        into targetID: String,
        relations: PersonRelations? = nil,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> PersonRecipientBindings {
        let resolvedRelations = relations ?? PeopleRelationStore.relations(defaults)
        let before = bindings(defaults)
        let after = before.merging(sourceID: sourceID, into: targetID, relations: resolvedRelations)
        if after != before { save(after, defaults: defaults) }
        return after
    }

    /// Reconciles stored bindings against current people and relations: drops
    /// bindings for deleted people or anyone marked `.me`, and clears `autoSend`
    /// if a person is no longer `.partner`.
    @discardableResult
    static func reconcile(
        existingPersonIDs: Set<String>? = nil,
        relations: PersonRelations? = nil,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> Bool {
        let resolvedRelations = relations ?? PeopleRelationStore.relations(defaults)
        let before = bindings(defaults)
        let after = before.reconciling(relations: resolvedRelations, existingPersonIDs: existingPersonIDs)
        guard after != before else { return false }
        save(after, defaults: defaults)
        return true
    }

    // MARK: Canonical JSON payload

    /// Deterministic JSON encoding shared by local `LocalDecision` storage and
    /// future encrypted `moments-own` cross-device sync (S2).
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
