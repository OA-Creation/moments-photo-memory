import Foundation

/// Plain person summary used by Settings and Recent person-binding views.
public struct PersonBindingPersonSummary: Identifiable, Equatable, Hashable, Sendable {
    public let id: String, name: String, relation: PersonRelation?, photoCount: Int

    public init(id: String, name: String, relation: PersonRelation?, photoCount: Int = 0) {
        self.id = id; self.name = name; self.relation = relation; self.photoCount = photoCount
    }

    public var isBindable: Bool { PersonRecipientBindings.canBind(relation: relation) }
    public var isPartner: Bool { relation?.role == .partner }
}

/// Plain circle summary used by Settings and Recent person-binding target pickers.
public struct PersonBindingCircleSummary: Identifiable, Equatable, Hashable, Sendable {
    public let id: String, name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

/// Selectable recipient target for binding a person (couple stream or a circle).
public struct PersonBindingTargetOption: Identifiable, Equatable, Hashable, Sendable {
    public let target: PersonRecipientTarget, circleName: String?

    public var id: String {
        switch target {
        case .partner: "partner"
        case .circle(let id): "circle:\(id)"
        }
    }

    public init(target: PersonRecipientTarget, circleName: String? = nil) {
        self.target = target; self.circleName = circleName
    }
}

/// Pure grouping and validation model for iPhone Settings › Memories & Daily ›
/// Who photos auto-send to, and for the Recent avatar long-press bind menu.
public struct PersonBindingListModel: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Hashable, Sendable {
        public let personID: String, personName: String, relation: PersonRelation?
        public let binding: PersonRecipientBinding, targetCircleName: String?, canEnableAutoSend: Bool
        public var id: String { personID }
        public var effectiveAutoSend: Bool { canEnableAutoSend && binding.autoSend }
    }

    public let partnerRows: [Row], otherRows: [Row]
    public let bindablePeople: [PersonBindingPersonSummary], unboundBindablePeople: [PersonBindingPersonSummary]
    public let targetOptions: [PersonBindingTargetOption]

    public var boundCount: Int { partnerRows.count + otherRows.count }
    public var isEmpty: Bool { boundCount == 0 }

    public static func build(
        people: [PersonBindingPersonSummary],
        circles: [PersonBindingCircleSummary],
        bindings: PersonRecipientBindings
    ) -> PersonBindingListModel {
        var seenPersonIDs: Set<String> = []
        let uniquePeople = people.filter { seenPersonIDs.insert($0.id).inserted }
        let peopleByID = Dictionary(uniquePeople.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let circlesByID = Dictionary(circles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let relations = PersonRelations(
            Dictionary(uniquePeople.compactMap { p in p.relation.map { (p.id, $0) } }, uniquingKeysWith: { first, _ in first })
        )

        var partnerRows: [Row] = [], otherRows: [Row] = []
        for binding in bindings.sortedBindings(relations: relations) {
            guard let person = peopleByID[binding.personID],
                  PersonRecipientBindings.canBind(relation: person.relation) else { continue }
            let name = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let canAutoSend = PersonRecipientBindings.canEnableAutoSend(relation: person.relation, target: binding.target)
            let circleName: String? = if case .circle(let id) = binding.target { circlesByID[id]?.name } else { nil }
            let row = Row(
                personID: binding.personID, personName: name, relation: person.relation,
                binding: binding, targetCircleName: circleName, canEnableAutoSend: canAutoSend
            )
            if canAutoSend { partnerRows.append(row) } else { otherRows.append(row) }
        }

        let orderedBindable = uniquePeople
            .filter { $0.isBindable && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if lhs.isPartner != rhs.isPartner { return lhs.isPartner }
                if lhs.photoCount != rhs.photoCount { return lhs.photoCount > rhs.photoCount }
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return cmp != .orderedSame ? cmp == .orderedAscending : lhs.id < rhs.id
            }
        let boundIDs = Set(partnerRows.map(\.personID)).union(otherRows.map(\.personID))
        let sortedCircles = circles.sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp != .orderedSame ? cmp == .orderedAscending : $0.id < $1.id
        }
        return PersonBindingListModel(
            partnerRows: partnerRows,
            otherRows: otherRows,
            bindablePeople: orderedBindable,
            unboundBindablePeople: orderedBindable.filter { !boundIDs.contains($0.id) },
            targetOptions: [PersonBindingTargetOption(target: .partner)] + sortedCircles.map { PersonBindingTargetOption(target: .circle($0.id), circleName: $0.name) }
        )
    }

    public static func canBind(personID: String, in people: [PersonBindingPersonSummary]) -> Bool {
        people.first(where: { $0.id == personID })?.isBindable ?? false
    }

    public static func canToggleAutoSend(for binding: PersonRecipientBinding?, relation: PersonRelation?) -> Bool {
        guard let binding else { return false }
        return PersonRecipientBindings.canEnableAutoSend(relation: relation, target: binding.target)
    }
}
