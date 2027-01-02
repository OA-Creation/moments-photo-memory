import Foundation
import MomentsCore
import SwiftData

enum PeopleStoreActions {
    /// The owner's rule: a person needs at least this many faces to be a card
    /// (the same number as `PeopleGroupingParameters.minSize`, which the
    /// grouping uses). Fewer are loose faces, never a card and never a
    /// "same person?" question.
    static let minimumCardFaces = 3
    /// Local person IDs the user chose to keep apart from a same-named person.
    /// Only opaque IDs are stored here, never names, faces or embeddings.
    static let keepSeparateKey = PeopleDecisionKeys.keepSeparate
    /// Person ID (or `groupKey` of an unnamed group) → face ID of the key
    /// photo the user picked. Opaque IDs only.
    static let keyFacesKey = PeopleDecisionKeys.keyFaces
    /// Pair keys of the "same person?" questions, in asking order. Opaque IDs only.
    static let questionsKey = PeopleDecisionKeys.questions
    /// Pair keys the user answered "no". A "no" is never asked again.
    static let declinedPairsKey = PeopleDecisionKeys.declinedPairs
    /// "Yes, same person" answers between two unnamed cards, one entry per
    /// answer: the face IDs of each card, comma-separated, the two cards joined
    /// by "|". Opaque IDs only. Every grouping run joins the two cards again
    /// (`PeopleAssignmentPlanner`, rule 3b), so a new import cannot split them.
    static let sameCardsKey = PeopleDecisionKeys.sameCards

    /// Where an unnamed group's key face is kept until it gets a name.
    static func groupKey(_ clusterID: String) -> String { "cluster." + clusterID }

    static func keyFaceID(for personID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> String? {
        (defaults.dictionary(forKey: keyFacesKey) as? [String: String])?[personID]
    }

    static func setKeyFace(_ faceID: String?, for personID: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        var faces = (defaults.dictionary(forKey: keyFacesKey) as? [String: String]) ?? [:]
        faces[personID] = faceID
        if faces.isEmpty { defaults.removeObject(forKey: keyFacesKey) } else { defaults.set(faces, forKey: keyFacesKey) }
    }

    /// Two person names are the same when they match after trimming, ignoring
    /// case and full-width/half-width forms (so "Ａｌｉｃｅ" equals "alice").
    static func namesMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        let left = (lhs ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let right = (rhs ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return left.compare(right, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
    }

    static func keepSeparateIDs(_ defaults: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        Set(defaults.stringArray(forKey: keepSeparateKey) ?? [])
    }

    static func setKeepSeparate(_ personID: String, _ isSeparate: Bool, defaults: any DecisionStore = LibraryDecisions.shared) {
        var ids = keepSeparateIDs(defaults)
        let changed = isSeparate ? ids.insert(personID).inserted : ids.remove(personID) != nil
        guard changed else { return }
        if ids.isEmpty { defaults.removeObject(forKey: keepSeparateKey) } else { defaults.set(ids.sorted(), forKey: keepSeparateKey) }
    }

    // MARK: - "Same person?" questions

    static func storedQuestions(_ defaults: any DecisionStore = LibraryDecisions.shared) -> [String] {
        defaults.stringArray(forKey: questionsKey) ?? []
    }

    /// Saves the planner's questions as pair keys: same order, no duplicates.
    static func storeQuestions(_ questions: [PeoplePlannerQuestion], defaults: any DecisionStore = LibraryDecisions.shared) {
        var seen = Set<String>()
        let keys: [String] = questions.compactMap { (question: PeoplePlannerQuestion) -> String? in
            let key = PeopleAssignmentPlanner.pairKey(question.first, question.second)
            return seen.insert(key).inserted ? key : nil
        }
        if keys.isEmpty { defaults.removeObject(forKey: questionsKey) } else { defaults.set(keys, forKey: questionsKey) }
    }

    static func declinedPairs(_ defaults: any DecisionStore = LibraryDecisions.shared) -> Set<String> {
        Set(defaults.stringArray(forKey: declinedPairsKey) ?? [])
    }

    static func sameCardAnswers(_ defaults: any DecisionStore = LibraryDecisions.shared) -> [PeopleSameCardAnswer] {
        (defaults.stringArray(forKey: sameCardsKey) ?? []).compactMap { (entry: String) -> PeopleSameCardAnswer? in
            let halves = entry.split(separator: "|", omittingEmptySubsequences: false)
            guard halves.count == 2 else { return nil }
            let first: Set<String> = Set(halves[0].split(separator: ",").map(String.init))
            let second: Set<String> = Set(halves[1].split(separator: ",").map(String.init))
            guard !first.isEmpty, !second.isEmpty else { return nil }
            return PeopleSameCardAnswer(first: first, second: second)
        }
    }

    /// The most faces kept per card for one answer. The planner finds a card
    /// again by where most of these faces landed, so a sample works as well as
    /// every face, and a library of large cards keeps the list small.
    static let sameCardSampleSize = 50

    /// Keeps a "yes" between two unnamed cards: the faces each card holds now
    /// (up to ``sameCardSampleSize`` each).
    static func rememberSameCards(first: [String], second: [String], defaults: any DecisionStore = LibraryDecisions.shared) {
        guard !first.isEmpty, !second.isEmpty else { return }
        let firstSample: [String] = Array(first.sorted().prefix(sameCardSampleSize))
        let secondSample: [String] = Array(second.sorted().prefix(sameCardSampleSize))
        let entry: String = firstSample.joined(separator: ",") + "|" + secondSample.joined(separator: ",")
        var stored: [String] = defaults.stringArray(forKey: sameCardsKey) ?? []
        guard !stored.contains(entry) else { return }
        stored.append(entry)
        defaults.set(stored, forKey: sameCardsKey)
    }

    /// Inverse of `PeopleAssignmentPlanner.pairKey`: "person:<id>" /
    /// "cluster:<id>" halves joined by "|".
    static func sides(of pairKey: String) -> (PeoplePlannerSide, PeoplePlannerSide)? {
        let halves = pairKey.split(separator: "|", omittingEmptySubsequences: false)
        guard halves.count == 2,
              let first = side(of: String(halves[0])),
              let second = side(of: String(halves[1]))
        else { return nil }
        return (first, second)
    }

    /// One "person:<id>" or "cluster:<id>" half of a pair key.
    private static func side(of half: String) -> PeoplePlannerSide? {
        guard let colon = half.firstIndex(of: ":") else { return nil }
        let kind = half[half.startIndex..<colon]
        let id = String(half[half.index(after: colon)...])
        guard !id.isEmpty else { return nil }
        switch kind {
        case "person": return .person(id)
        case "cluster": return .cluster(id)
        default: return nil
        }
    }

    /// "Yes, same person".
    /// - Person + cluster: every face with that clusterID and no person gets the
    ///   person, confirmed by the user, and loses that person from its rejected
    ///   list.
    /// - Cluster + cluster: the second cluster's faces take the first one's
    ///   clusterID (still unconfirmed), and the answer is kept with both
    ///   cards' faces, so later grouping runs keep the two together.
    /// - Person + person never happens; ignore it.
    /// Then the key leaves the stored questions. Save.
    static func answerSame(_ pairKey: String, observations: [FaceObservation], context: ModelContext, defaults: any DecisionStore = LibraryDecisions.shared) {
        _ = answerSameWithUndoSnapshot(pairKey, observations: observations, context: context, defaults: defaults)
    }

    /// Same as ``answerSame(_:observations:context:defaults:)``, returning a
    /// lossless ``MergePeopleSnapshot`` when at least one face moved so Undo
    /// (`⌘Z` or the floating Undo pill) can split the pair back identically.
    @discardableResult
    static func answerSameWithUndoSnapshot(
        _ pairKey: String,
        observations: [FaceObservation],
        context: ModelContext,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> MergePeopleSnapshot? {
        guard let (first, second) = sides(of: pairKey) else {
            removeFromStoredQuestions(pairKey, defaults: defaults)
            return nil
        }

        let previousQuestions = storedQuestions(defaults)
        let previousDeclined = defaults.stringArray(forKey: declinedPairsKey) ?? []
        let previousSameCards = defaults.stringArray(forKey: sameCardsKey) ?? []
        let previousRelations = PeopleRelationStore.relations(defaults)
        let previousGroupMembers = PeopleGroupStore.allMembers(defaults: defaults)
        let filters: UserDefaults = (defaults as? UserDefaults) ?? .standard
        let previousLibraryFilter = filters.string(forKey: "moments.library.person")

        var capturedFaces: [MergePeopleSnapshot.FaceState] = []
        let sourceID: String
        let targetID: String
        let sourceKeyOwner: String
        let targetKeyOwner: String
        let previousSourceKeyFace: String?
        let previousTargetKeyFace: String?

        switch (first, second) {
        case let (.person(personID), .cluster(clusterID)),
             let (.cluster(clusterID), .person(personID)):
            sourceID = clusterID
            targetID = personID
            sourceKeyOwner = groupKey(clusterID)
            targetKeyOwner = personID
            previousSourceKeyFace = keyFaceID(for: sourceKeyOwner, defaults: defaults)
            previousTargetKeyFace = keyFaceID(for: targetKeyOwner, defaults: defaults)

            for face in observations where face.personID == nil && face.clusterID == clusterID {
                capturedFaces.append(.init(
                    id: face.id,
                    personID: face.personID,
                    clusterID: face.clusterID,
                    confirmed: face.confirmed,
                    assignmentSource: face.assignmentSource,
                    rejectedPersonIDs: face.rejectedPersonIDs
                ))
                face.personID = personID
                face.clusterID = nil
                face.confirmed = true
                face.assignmentSource = "user"
                var rejected = face.rejectedPersonIDSet
                if rejected.remove(personID) != nil {
                    face.rejectedPersonIDs = rejected.sorted().joined(separator: ",")
                }
                face.updatedAt = .edited(after: face.updatedAt)
            }
            if !capturedFaces.isEmpty {
                if previousTargetKeyFace == nil, let sourceKey = previousSourceKeyFace {
                    setKeyFace(sourceKey, for: targetKeyOwner, defaults: defaults)
                }
                setKeyFace(nil, for: sourceKeyOwner, defaults: defaults)
            }

        case let (.cluster(targetClusterID), .cluster(mergedClusterID)):
            sourceID = mergedClusterID
            targetID = targetClusterID
            sourceKeyOwner = groupKey(mergedClusterID)
            targetKeyOwner = groupKey(targetClusterID)
            previousSourceKeyFace = keyFaceID(for: sourceKeyOwner, defaults: defaults)
            previousTargetKeyFace = keyFaceID(for: targetKeyOwner, defaults: defaults)

            let targetFaces: [String] = observations
                .filter { (face: FaceObservation) -> Bool in face.personID == nil && face.clusterID == targetClusterID }
                .map(\.id)
            let mergedFaces: [String] = observations
                .filter { (face: FaceObservation) -> Bool in face.personID == nil && face.clusterID == mergedClusterID }
                .map(\.id)
            rememberSameCards(first: targetFaces, second: mergedFaces, defaults: defaults)
            for face in observations where face.personID == nil && face.clusterID == mergedClusterID {
                capturedFaces.append(.init(
                    id: face.id,
                    personID: face.personID,
                    clusterID: face.clusterID,
                    confirmed: face.confirmed,
                    assignmentSource: face.assignmentSource,
                    rejectedPersonIDs: face.rejectedPersonIDs
                ))
                face.clusterID = targetClusterID
                face.updatedAt = .edited(after: face.updatedAt)
            }
            if !capturedFaces.isEmpty {
                if previousTargetKeyFace == nil, let sourceKey = previousSourceKeyFace {
                    setKeyFace(sourceKey, for: targetKeyOwner, defaults: defaults)
                }
                setKeyFace(nil, for: sourceKeyOwner, defaults: defaults)
            }

        case (.person, .person):
            removeFromStoredQuestions(pairKey, defaults: defaults)
            return nil
        }

        removeFromStoredQuestions(pairKey, defaults: defaults)
        if context.hasChanges { context.saveOrReport() }
        guard !capturedFaces.isEmpty else { return nil }

        return MergePeopleSnapshot(
            sourceID: sourceID,
            targetID: targetID,
            sourceName: nil,
            sourceHidden: false,
            sourceCreatedAt: .now,
            sourceUpdatedAt: .now,
            faces: capturedFaces,
            groupRules: [],
            previousLibraryFilterPersonID: previousLibraryFilter,
            sourceWasKeepSeparate: false,
            previousSourceKeyFaceID: previousSourceKeyFace,
            previousTargetKeyFaceID: previousTargetKeyFace,
            previousRelations: previousRelations,
            previousQuestions: previousQuestions,
            previousDeclinedPairs: previousDeclined,
            previousGroupMembers: previousGroupMembers,
            previousSourceAvatarData: nil,
            recreatesSourcePerson: false,
            sourceKeyFaceOwner: sourceKeyOwner,
            targetKeyFaceOwner: targetKeyOwner,
            previousSameCards: previousSameCards
        )
    }

    /// "No". The key joins declinedPairs and leaves the stored questions.
    static func answerDifferent(_ pairKey: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        var declined = declinedPairs(defaults)
        declined.insert(pairKey)
        defaults.set(declined.sorted(), forKey: declinedPairsKey)
        removeFromStoredQuestions(pairKey, defaults: defaults)
    }

    /// "Skip for now": the key moves to the end of the stored questions.
    static func skip(_ pairKey: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        var stored = storedQuestions(defaults)
        stored.removeAll { (key: String) -> Bool in key == pairKey }
        stored.append(pairKey)
        defaults.set(stored, forKey: questionsKey)
    }

    /// The stored questions whose two sides still exist. A person side needs a
    /// visible person with at least one face. A cluster side needs at least
    /// ``minimumCardFaces`` faces with that clusterID and no person: a card
    /// that shrank below that is loose faces now, so its question is not asked.
    static func liveQuestions(observations: [FaceObservation], people: [Person], defaults: any DecisionStore = LibraryDecisions.shared) -> [String] {
        let visible = Set(people.filter { (person: Person) -> Bool in !person.hidden }.map(\.id))
        var peopleWithFaces = Set<String>()
        var clusterFaceCounts: [String: Int] = [:]
        for face in observations {
            if let personID = face.personID, visible.contains(personID) {
                peopleWithFaces.insert(personID)
            }
            if face.personID == nil, let clusterID = face.clusterID {
                clusterFaceCounts[clusterID, default: 0] += 1
            }
        }
        return storedQuestions(defaults).filter { (key: String) -> Bool in
            guard let (first, second) = sides(of: key) else { return false }
            return isLive(first, peopleWithFaces: peopleWithFaces, clusterFaceCounts: clusterFaceCounts)
                && isLive(second, peopleWithFaces: peopleWithFaces, clusterFaceCounts: clusterFaceCounts)
        }
    }

    /// The stored questions whose two sides still exist in a prebuilt
    /// ``PeopleFaceIndex`` (avoids loading every `FaceObservation` on the main
    /// thread).
    static func liveQuestions(in index: PeopleFaceIndex, people: [Person], defaults: any DecisionStore = LibraryDecisions.shared) -> [String] {
        let visible = Set(people.filter { (person: Person) -> Bool in !person.hidden }.map(\.id))
        return storedQuestions(defaults).filter { (key: String) -> Bool in
            guard let (first, second) = sides(of: key) else { return false }
            return isLive(first, in: index, visiblePeople: visible)
                && isLive(second, in: index, visiblePeople: visible)
        }
    }

    private static func isLive(_ side: PeoplePlannerSide, in index: PeopleFaceIndex, visiblePeople: Set<String>) -> Bool {
        switch side {
        case .person(let id): return visiblePeople.contains(id) && !index.faceIDs(personID: id).isEmpty
        case .cluster(let id): return index.faceIDs(clusterID: id).count >= minimumCardFaces
        }
    }

    private static func isLive(_ side: PeoplePlannerSide, peopleWithFaces: Set<String>, clusterFaceCounts: [String: Int]) -> Bool {
        switch side {
        case .person(let id): return peopleWithFaces.contains(id)
        case .cluster(let id): return (clusterFaceCounts[id] ?? 0) >= minimumCardFaces
        }
    }

    private static func removeFromStoredQuestions(_ pairKey: String, defaults: any DecisionStore) {
        var stored = storedQuestions(defaults)
        stored.removeAll { (key: String) -> Bool in key == pairKey }
        if stored.isEmpty { defaults.removeObject(forKey: questionsKey) } else { defaults.set(stored, forKey: questionsKey) }
    }

    private static func isOlder(_ lhs: Person, _ rhs: Person) -> Bool {
        (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id)
    }

    /// The visible person a new name should merge into: the oldest non-hidden
    /// person with an equal name that the user has not kept separate.
    static func mergeCandidate(forName name: String, people: [Person], excluding excludedID: String? = nil, defaults: any DecisionStore = LibraryDecisions.shared) -> Person? {
        let separate = keepSeparateIDs(defaults)
        return people
            .filter { !$0.hidden && $0.id != excludedID && !separate.contains($0.id) && namesMatch($0.name, name) }
            .min(by: isOlder)
    }

    /// Names a group of faces as a user-confirmed person. With `target`, the
    /// faces join that existing person through ``merge``; otherwise a new
    /// person is created, optionally marked to stay apart from same-named people.
    @discardableResult
    static func name(
        faces: [FaceObservation],
        as name: String,
        mergingInto target: Person?,
        keepSeparate: Bool,
        people: [Person],
        observations: [FaceObservation],
        context: ModelContext,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> String? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !faces.isEmpty else { return nil }
        let person = Person(name: value)
        context.insert(person)
        for face in faces {
            face.personID = person.id
            face.clusterID = nil
            face.confirmed = true
            face.assignmentSource = "user"
            face.updatedAt = .edited(after: face.updatedAt)
        }
        guard let target, !target.hidden, target.id != person.id else {
            if keepSeparate { setKeepSeparate(person.id, true, defaults: defaults) }
            return person.id
        }
        var seen = Set<ObjectIdentifier>()
        let allFaces = (faces + observations).filter { seen.insert(ObjectIdentifier($0)).inserted }
        merge(sourceID: person.id, into: target.id, people: people + [person], observations: allFaces, context: context, defaults: defaults)
        // Naming these faces is an explicit choice, so it overrides an older
        // "not this person" rejection of the same person.
        for face in faces {
            var rejected = face.rejectedPersonIDSet
            guard rejected.remove(target.id) != nil else { continue }
            face.rejectedPersonIDs = rejected.sorted().joined(separator: ",")
        }
        return target.id
    }

    /// "Ignore this group": the one button for a stranger the user does not
    /// want to name and for a game or cartoon character the detector takes for
    /// a face. The faces move to a new hidden, unnamed person, so they leave
    /// the page, and look-alike faces found later join them there instead of
    /// coming back as a group. Faces that already have a person are left alone.
    /// Returns nil when there was nothing to hide.
    @discardableResult
    static func ignore(faces: [FaceObservation], context: ModelContext) -> Person? {
        let free = faces.filter { (face: FaceObservation) -> Bool in face.personID == nil }
        guard !free.isEmpty else { return nil }
        let person = Person(id: UUID().uuidString, name: nil, hidden: true)
        context.insert(person)
        for face in free {
            face.personID = person.id
            face.clusterID = nil
            face.confirmed = true
            face.assignmentSource = "user"
            face.updatedAt = .edited(after: face.updatedAt)
        }
        context.saveOrReport()
        return person
    }

    /// The ignored groups ``ignore(faces:context:)`` makes: hidden people
    /// without a name, oldest first. A hidden person that has a name was
    /// hidden another way and is not an ignored group.
    static func ignoredPeople(_ people: [Person]) -> [Person] {
        people
            .filter { (person: Person) -> Bool in
                person.hidden && (person.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted { (lhs: Person, rhs: Person) -> Bool in (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id) }
    }

    /// Restores one ignored group: its faces go back to unnamed, unconfirmed
    /// faces with a "pending-" cluster ID, so the next scan groups them again,
    /// and the hidden person is deleted. Returns the faces it released.
    @discardableResult
    static func restoreIgnored(personID: String, observations: [FaceObservation], context: ModelContext) -> [FaceObservation] {
        let released: [FaceObservation] = observations.filter { (face: FaceObservation) -> Bool in
            face.personID == personID
        }
        for face in released {
            face.personID = nil
            face.clusterID = "pending-\(face.id)"
            face.confirmed = false
            face.assignmentSource = "auto"
            face.updatedAt = .edited(after: face.updatedAt)
        }
        let people: [Person] = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        if let person = people.first(where: { (person: Person) -> Bool in person.id == personID }) {
            context.delete(person)
        }
        if context.hasChanges { context.saveOrReport() }
        return released
    }

    /// Merges visible people whose names are equal into the oldest of them,
    /// skipping anyone the user kept separate. Returns how many were merged.
    @discardableResult
    static func mergeDuplicateNames(people: [Person], observations: [FaceObservation], context: ModelContext, defaults: any DecisionStore = LibraryDecisions.shared) -> Int {
        let separate = keepSeparateIDs(defaults)
        let candidates = people
            .filter { !$0.hidden && !separate.contains($0.id) && $0.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
            .sorted(by: isOlder)
        var keepers: [Person] = []
        var merged = 0
        for person in candidates {
            if let keeper = keepers.first(where: { namesMatch($0.name, person.name) }) {
                merge(sourceID: person.id, into: keeper.id, people: people, observations: observations, context: context, defaults: defaults)
                merged += 1
            } else {
                keepers.append(person)
            }
        }
        return merged
    }

    /// Full state captured before merging `sourceID` into `targetID`, so Undo
    /// (`⌘Z` or the bottom undo banner) restores faces, rejections, person
    /// metadata, smart-group rules, relations, key faces, questions and avatar.
    struct MergePeopleSnapshot: Equatable {
        struct FaceState: Equatable {
            let id: String
            let personID: String?
            let clusterID: String?
            let confirmed: Bool
            let assignmentSource: String
            let rejectedPersonIDs: String
        }

        struct GroupRuleState: Equatable {
            let groupID: String
            let rules: UserGroupRuleSet
        }

        let sourceID: String
        let targetID: String
        let sourceName: String?
        let sourceHidden: Bool
        let sourceCreatedAt: Date
        let sourceUpdatedAt: Date
        let faces: [FaceState]
        let groupRules: [GroupRuleState]
        let previousLibraryFilterPersonID: String?
        let sourceWasKeepSeparate: Bool
        let previousSourceKeyFaceID: String?
        let previousTargetKeyFaceID: String?
        let previousRelations: PersonRelations
        let previousQuestions: [String]
        let previousDeclinedPairs: [String]
        let previousGroupMembers: [String: Set<String>]
        let previousSourceAvatarData: Data?
        let recreatesSourcePerson: Bool
        let sourceKeyFaceOwner: String
        let targetKeyFaceOwner: String
        let previousSameCards: [String]
    }

    static func merge(
        sourceID: String,
        into targetID: String,
        people: [Person],
        observations: [FaceObservation],
        context: ModelContext,
        defaults: any DecisionStore = LibraryDecisions.shared,
        avatars: PersonAvatarFiles? = nil
    ) {
        _ = mergeWithUndoSnapshot(
            sourceID: sourceID,
            into: targetID,
            people: people,
            observations: observations,
            context: context,
            defaults: defaults,
            avatars: avatars
        )
    }

    @discardableResult
    static func mergeWithUndoSnapshot(
        sourceID: String,
        into targetID: String,
        people: [Person],
        observations: [FaceObservation],
        context: ModelContext,
        defaults: any DecisionStore = LibraryDecisions.shared,
        avatars: PersonAvatarFiles? = nil
    ) -> MergePeopleSnapshot? {
        guard sourceID != targetID else { return nil }
        let source = people.first(where: { $0.id == sourceID })

        let filters: UserDefaults = (defaults as? UserDefaults) ?? .standard
        let filterKey = "moments.library.person"
        let previousLibraryFilter = filters.string(forKey: filterKey)
        let sourceWasKeepSeparate = keepSeparateIDs(defaults).contains(sourceID)
        let previousSourceKeyFace = keyFaceID(for: sourceID, defaults: defaults)
        let previousTargetKeyFace = keyFaceID(for: targetID, defaults: defaults)
        let previousRelations = PeopleRelationStore.relations(defaults)
        let previousQuestions = storedQuestions(defaults)
        let previousDeclined = defaults.stringArray(forKey: declinedPairsKey) ?? []
        let previousSameCards = defaults.stringArray(forKey: sameCardsKey) ?? []
        let previousGroupMembers = PeopleGroupStore.allMembers(defaults: defaults)
        let previousSourceAvatarData = avatars?.data(personID: sourceID)

        var capturedFaces: [MergePeopleSnapshot.FaceState] = []
        var capturedFaceIDs = Set<String>()
        func capture(_ face: FaceObservation) {
            guard capturedFaceIDs.insert(face.id).inserted else { return }
            capturedFaces.append(.init(
                id: face.id,
                personID: face.personID,
                clusterID: face.clusterID,
                confirmed: face.confirmed,
                assignmentSource: face.assignmentSource,
                rejectedPersonIDs: face.rejectedPersonIDs
            ))
        }

        for face in observations where face.personID == sourceID {
            capture(face)
            face.personID = targetID
            var rejected = face.rejectedPersonIDSet
            let hadSource = rejected.remove(sourceID) != nil
            // Merging `source` into `target` clears any prior "not target"
            // self-rejection on migrated faces so the next scan will not evict them.
            rejected.remove(targetID)
            if hadSource { rejected.insert(targetID) }
            face.rejectedPersonIDs = rejected.sorted().joined(separator: ",")
            face.updatedAt = .edited(after: face.updatedAt)
        }
        for face in observations {
            var rejected = face.rejectedPersonIDSet
            guard rejected.remove(sourceID) != nil else { continue }
            capture(face)
            if face.personID != targetID {
                rejected.insert(targetID)
            }
            face.rejectedPersonIDs = rejected.sorted().joined(separator: ",")
            face.updatedAt = .edited(after: face.updatedAt)
        }

        var capturedGroups: [MergePeopleSnapshot.GroupRuleState] = []
        for group in (try? context.fetch(FetchDescriptor<UserGroup>())) ?? [] {
            var rules = group.rules
            var changed = false
            for index in rules.rules.indices where rules.rules[index].field == .person && rules.rules[index].value == sourceID {
                if !changed {
                    capturedGroups.append(.init(groupID: group.id, rules: group.rules))
                }
                rules.rules[index].value = targetID
                changed = true
            }
            if changed { group.rules = rules; group.updatedAt = .edited(after: group.updatedAt) }
        }
        if previousLibraryFilter == sourceID {
            filters.set(targetID, forKey: filterKey)
        }
        setKeepSeparate(sourceID, false, defaults: defaults)
        if previousTargetKeyFace == nil, let sourceKey = previousSourceKeyFace {
            setKeyFace(sourceKey, for: targetID, defaults: defaults)
        }
        setKeyFace(nil, for: sourceID, defaults: defaults)
        PeopleRelationStore.merge(sourceID: sourceID, into: targetID, defaults: defaults)
        PeopleGroupStore.merge(sourceID: sourceID, into: targetID, defaults: defaults)
        rewritePairKeys(sourceID: sourceID, into: targetID, defaults: defaults)
        avatars?.remove(personID: sourceID)
        if let source { context.delete(source) }

        return MergePeopleSnapshot(
            sourceID: sourceID,
            targetID: targetID,
            sourceName: source?.name,
            sourceHidden: source?.hidden ?? false,
            sourceCreatedAt: source?.createdAt ?? .now,
            sourceUpdatedAt: source?.updatedAt ?? .now,
            faces: capturedFaces,
            groupRules: capturedGroups,
            previousLibraryFilterPersonID: previousLibraryFilter,
            sourceWasKeepSeparate: sourceWasKeepSeparate,
            previousSourceKeyFaceID: previousSourceKeyFace,
            previousTargetKeyFaceID: previousTargetKeyFace,
            previousRelations: previousRelations,
            previousQuestions: previousQuestions,
            previousDeclinedPairs: previousDeclined,
            previousGroupMembers: previousGroupMembers,
            previousSourceAvatarData: previousSourceAvatarData,
            recreatesSourcePerson: true,
            sourceKeyFaceOwner: sourceID,
            targetKeyFaceOwner: targetID,
            previousSameCards: previousSameCards
        )
    }

    /// Reverses a previous `mergeWithUndoSnapshot` or
    /// `answerSameWithUndoSnapshot`, recreating a deleted source `Person` when
    /// applicable and restoring faces, rejections, smart-group rules,
    /// relations, key faces, questions, same-card answers, groups and avatar.
    static func restore(
        _ snapshot: MergePeopleSnapshot,
        context: ModelContext,
        defaults: any DecisionStore = LibraryDecisions.shared,
        avatars: PersonAvatarFiles? = nil
    ) {
        if snapshot.recreatesSourcePerson {
            let existingPeople = (try? context.fetch(FetchDescriptor<Person>())) ?? []
            if !existingPeople.contains(where: { $0.id == snapshot.sourceID }) {
                let restored = Person(
                    id: snapshot.sourceID,
                    name: snapshot.sourceName,
                    hidden: snapshot.sourceHidden,
                    createdAt: snapshot.sourceCreatedAt,
                    updatedAt: snapshot.sourceUpdatedAt
                )
                context.insert(restored)
            }
        }
        let faceIDs = snapshot.faces.map(\.id)
        if !faceIDs.isEmpty {
            let fetched = (try? context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate { faceIDs.contains($0.id) }))) ?? []
            let byID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for saved in snapshot.faces {
                guard let face = byID[saved.id] else { continue }
                face.personID = saved.personID
                face.clusterID = saved.clusterID
                face.confirmed = saved.confirmed
                face.assignmentSource = saved.assignmentSource
                face.rejectedPersonIDs = saved.rejectedPersonIDs
                face.updatedAt = .edited(after: face.updatedAt)
            }
        }
        if !snapshot.groupRules.isEmpty {
            let groups = (try? context.fetch(FetchDescriptor<UserGroup>())) ?? []
            let byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for saved in snapshot.groupRules {
                guard let group = byID[saved.groupID] else { continue }
                group.rules = saved.rules
                group.updatedAt = .edited(after: group.updatedAt)
            }
        }
        let filters: UserDefaults = (defaults as? UserDefaults) ?? .standard
        let filterKey = "moments.library.person"
        if let previous = snapshot.previousLibraryFilterPersonID {
            filters.set(previous, forKey: filterKey)
        } else if filters.string(forKey: filterKey) == snapshot.targetID {
            filters.removeObject(forKey: filterKey)
        }
        if snapshot.recreatesSourcePerson {
            setKeepSeparate(snapshot.sourceID, snapshot.sourceWasKeepSeparate, defaults: defaults)
        }
        setKeyFace(snapshot.previousSourceKeyFaceID, for: snapshot.sourceKeyFaceOwner, defaults: defaults)
        setKeyFace(snapshot.previousTargetKeyFaceID, for: snapshot.targetKeyFaceOwner, defaults: defaults)
        PeopleRelationStore.save(snapshot.previousRelations, defaults: defaults)
        if snapshot.previousQuestions.isEmpty {
            defaults.removeObject(forKey: questionsKey)
        } else {
            defaults.set(snapshot.previousQuestions, forKey: questionsKey)
        }
        if snapshot.previousDeclinedPairs.isEmpty {
            defaults.removeObject(forKey: declinedPairsKey)
        } else {
            defaults.set(snapshot.previousDeclinedPairs, forKey: declinedPairsKey)
        }
        if snapshot.previousSameCards.isEmpty {
            defaults.removeObject(forKey: sameCardsKey)
        } else {
            defaults.set(snapshot.previousSameCards, forKey: sameCardsKey)
        }
        PeopleGroupStore.replaceAllMembers(snapshot.previousGroupMembers, defaults: defaults)
        if let data = snapshot.previousSourceAvatarData {
            _ = try? avatars?.write(data, personID: snapshot.sourceID)
        }
    }

    private static func rewritePairKeys(sourceID: String, into targetID: String, defaults: any DecisionStore) {
        func remap(_ side: PeoplePlannerSide) -> PeoplePlannerSide {
            if case .person(let id) = side, id == sourceID { return .person(targetID) }
            return side
        }
        let oldQuestions = storedQuestions(defaults)
        if !oldQuestions.isEmpty {
            var seen = Set<String>()
            var updated: [String] = []
            for key in oldQuestions {
                guard let (first, second) = sides(of: key) else { continue }
                let mappedFirst = remap(first)
                let mappedSecond = remap(second)
                if mappedFirst == mappedSecond { continue }
                if case .person = mappedFirst, case .person = mappedSecond { continue }
                let nextKey = PeopleAssignmentPlanner.pairKey(mappedFirst, mappedSecond)
                if seen.insert(nextKey).inserted { updated.append(nextKey) }
            }
            if updated != oldQuestions {
                if updated.isEmpty { defaults.removeObject(forKey: questionsKey) } else { defaults.set(updated, forKey: questionsKey) }
            }
        }
        let oldDeclined = defaults.stringArray(forKey: declinedPairsKey) ?? []
        if !oldDeclined.isEmpty {
            var updated = Set<String>()
            for key in oldDeclined {
                guard let (first, second) = sides(of: key) else {
                    updated.insert(key)
                    continue
                }
                let mappedFirst = remap(first)
                let mappedSecond = remap(second)
                if mappedFirst == mappedSecond { continue }
                updated.insert(PeopleAssignmentPlanner.pairKey(mappedFirst, mappedSecond))
            }
            let sorted = updated.sorted()
            if sorted != oldDeclined {
                if sorted.isEmpty { defaults.removeObject(forKey: declinedPairsKey) } else { defaults.set(sorted, forKey: declinedPairsKey) }
            }
        }
    }

    static func remove(face: FaceObservation) {
        let oldPersonID = face.personID
        if let personID = oldPersonID {
            face.reject(personID: personID)
        }
        face.personID = nil
        face.confirmed = false
        // Return the face to the planner as a pending auto face (with its
        // rejection recorded above) so it never gets frozen in limbo and can
        // join the right person on the next clustering pass.
        face.assignmentSource = "auto"
        face.clusterID = "pending-\(face.id)"
        face.updatedAt = .edited(after: face.updatedAt)
        // If this was the old person's last face, hide the now-empty person.
        if let oldPersonID, let context = face.modelContext {
            let faceID = face.id
            let others = FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID == oldPersonID && $0.id != faceID })
            if ((try? context.fetchCount(others)) ?? 0) == 0,
               let oldPerson = try? context.fetch(FetchDescriptor<Person>(predicate: #Predicate { $0.id == oldPersonID })).first,
               !oldPerson.hidden {
                oldPerson.hidden = true
                oldPerson.updatedAt = .edited(after: oldPerson.updatedAt)
            }
        }
    }

    static func hide(person: Person) {
        person.hidden = true
        person.updatedAt = .edited(after: person.updatedAt)
    }
}
