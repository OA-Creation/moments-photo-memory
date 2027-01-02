import Foundation
import MomentsCore
import SwiftData

/// "This isn't Anna, it's Ben": moves a face straight to the right person.
/// The face is confirmed for Ben and Anna is remembered as wrong for it, so a
/// later scan neither moves it back nor suggests Anna again.
@MainActor
enum FaceCorrection {
    /// A face and its old person before a reassignment, for Undo.
    struct Snapshot: Equatable {
        let faceID: String
        let personID: String?
        let clusterID: String?
        let confirmed: Bool
        let assignmentSource: String
        let rejectedPersonIDs: String
        /// Set when the face was the old person's last one and they were hidden.
        var hiddenPersonID: String?
        /// Set when the reassignment created the new person.
        var createdPersonID: String?

        init(_ face: FaceObservation) {
            faceID = face.id
            personID = face.personID
            clusterID = face.clusterID
            confirmed = face.confirmed
            assignmentSource = face.assignmentSource
            rejectedPersonIDs = face.rejectedPersonIDs
        }
    }

    /// Moves `face` to `target`. Returns nil when it already is theirs.
    @discardableResult
    static func reassign(_ face: FaceObservation, to target: Person, now: Date = .now) -> Snapshot? {
        guard face.personID != target.id || !face.confirmed || face.assignmentSource != "user" else { return nil }
        var snapshot = Snapshot(face)
        var rejected = face.rejectedPersonIDSet
        if let old = face.personID, old != target.id { rejected.insert(old) }
        rejected.remove(target.id)
        face.rejectedPersonIDs = rejected.sorted().joined(separator: ",")
        face.personID = target.id
        face.clusterID = nil
        face.confirmed = true
        face.assignmentSource = "user"
        face.updatedAt = .edited(after: face.updatedAt, now: now)
        if target.hidden {
            target.hidden = false
            target.updatedAt = .edited(after: target.updatedAt, now: now)
        }
        // The old person's last face: hide them, as removing it does.
        if let old = snapshot.personID, old != target.id,
           let context = face.modelContext,
           !hasOtherFaces(personID: old, than: face.id, context: context),
           let oldPerson = try? face.modelContext?.fetch(FetchDescriptor<Person>(predicate: #Predicate { $0.id == old })).first {
            oldPerson.hidden = true
            oldPerson.updatedAt = .edited(after: oldPerson.updatedAt, now: now)
            snapshot.hiddenPersonID = old
        }
        return snapshot
    }

    /// Moves `face` to the person called `name`, joining someone who already
    /// has that name or creating them.
    @discardableResult
    static func reassign(_ face: FaceObservation, toName name: String, people: [Person], context: ModelContext, now: Date = .now) -> Snapshot? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let existing = PeopleStoreActions.mergeCandidate(forName: value, people: people) {
            return reassign(face, to: existing, now: now)
        }
        let person = Person(name: value, createdAt: now, updatedAt: now)
        context.insert(person)
        var snapshot = reassign(face, to: person, now: now)
        snapshot?.createdPersonID = person.id
        return snapshot
    }

    /// Removes `face` from its current person ("Not <Name>"), recording a
    /// rejection and releasing it back to the planner as a pending auto face,
    /// returning a `Snapshot` for Undo.
    @discardableResult
    static func remove(_ face: FaceObservation, now: Date = .now) -> Snapshot? {
        guard face.personID != nil || face.confirmed else { return nil }
        var snapshot = Snapshot(face)
        let old = face.personID
        PeopleStoreActions.remove(face: face)
        face.updatedAt = .edited(after: face.updatedAt, now: now)
        if let old,
           let context = face.modelContext,
           !hasOtherFaces(personID: old, than: face.id, context: context),
           let oldPerson = try? context.fetch(FetchDescriptor<Person>(predicate: #Predicate { $0.id == old })).first,
           oldPerson.hidden {
            snapshot.hiddenPersonID = old
        }
        return snapshot
    }

    static func restore(_ snapshot: Snapshot, context: ModelContext, now: Date = .now) {
        let faceID = snapshot.faceID
        guard let face = try? context.fetch(FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.id == faceID })).first else { return }
        let people = (try? context.fetch(FetchDescriptor<Person>())) ?? []
        // A merge since then may have removed the old person; leave the face
        // where it is rather than pointing it at nobody.
        if let old = snapshot.personID, !people.contains(where: { $0.id == old }) { return }
        face.personID = snapshot.personID
        face.clusterID = snapshot.clusterID
        face.confirmed = snapshot.confirmed
        face.assignmentSource = snapshot.assignmentSource
        face.rejectedPersonIDs = snapshot.rejectedPersonIDs
        face.updatedAt = .edited(after: face.updatedAt, now: now)
        if let hidden = snapshot.hiddenPersonID, let person = people.first(where: { $0.id == hidden }) {
            person.hidden = false
            person.updatedAt = .edited(after: person.updatedAt, now: now)
        }
        if let created = snapshot.createdPersonID, let person = people.first(where: { $0.id == created }) {
            if !hasOtherFaces(personID: created, than: face.id, context: context) { context.delete(person) }
        }
    }

    /// Whether anyone's face other than `faceID` is still this person's,
    /// unsaved changes included. Asks the store for a count of that one
    /// person's faces rather than reading every face in the library.
    static func hasOtherFaces(personID: String, than faceID: String, context: ModelContext) -> Bool {
        let descriptor = FetchDescriptor<FaceObservation>(predicate: #Predicate { $0.personID == personID && $0.id != faceID })
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }

    static func message(movedTo name: String) -> String {
        String(localized: "Moved the face to \(name)")
    }
}
