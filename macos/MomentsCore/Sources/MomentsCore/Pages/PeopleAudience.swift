// high-risk: privacy: says who can see a chapter and its photos once more people than today's partner are shared with
import Foundation

public extension PeopleSharing {
    /// Everybody but the person in today's share who has access or a link that waits.
    fileprivate var more: [SharedPerson] {
        people.filter { (person: SharedPerson) -> Bool in person.id != .first && person.state != .left }
    }

    /// The chapters that somebody besides the person in today's share has, or
    /// will once they open their link. Asked once for a whole list of
    /// chapters, never for each row.
    var chapterIDsWithMorePeople: Set<String> {
        more.reduce(into: Set<String>()) { (ids: inout Set<String>, person: SharedPerson) -> Void in
            ids.formUnion(person.tripIDs)
        }
    }

    /// Whether a page may draw two faces for a chapter in today's share, which
    /// says that only two people see it. While the list is not read the flag
    /// answers: off, the faces stand there at once, as they always did.
    func isOnlyForTwo(chapterID: String) -> Bool {
        guard isListRead else { return !canInvite && more.isEmpty }
        return PeopleAudience.resolve(self, chapterID: chapterID) == .partnerOnly
    }
}

/// Who can see an open photo, counting everybody and not only the person in
/// today's share.
public enum PeopleAudience: Equatable, Sendable {
    /// Nobody else is concerned: ``PhotoAudience`` answers.
    case partnerOnly
    /// Nobody can say, as for a moment at every launch: the page says nothing,
    /// so that no line stands there and then changes.
    case notKnown
    /// It is shared, and not certainly with one person only.
    case morePeople

    /// What somebody had stays with them until their zone was cleared, which
    /// this device does not see: a chapter just taken back, a photo moved out
    /// of it. So once anybody else has joined, no photo is called theirs and
    /// the partner's alone, and naming who has the chapter would leave them out.
    /// This holds for every photo, whoever took it: one that is not this
    /// person's own can be a guest's, which today's partner never gets, also
    /// after that guest has left.
    @MainActor
    public static func resolve(_ sharing: any PeopleSharing, chapterID: String?) -> PeopleAudience {
        guard sharing.isListRead else { return .notKnown }
        let has: (SharedPerson) -> Bool = { (person: SharedPerson) -> Bool in
            chapterID.map { (id: String) -> Bool in person.tripIDs.contains(id) } ?? false
        }
        if sharing.more.contains(where: has) { return .morePeople }
        let mayHaveIt: Bool = sharing.people.contains { (person: SharedPerson) -> Bool in
            person.id != .first && (person.state != .waiting || !person.knowsTrips)
        }
        guard mayHaveIt else { return .partnerOnly }
        let isInTodaysShare: Bool = sharing.people.contains { (person: SharedPerson) -> Bool in
            person.id == .first && person.state != .left && has(person)
        }
        return isInTodaysShare ? .morePeople : .notKnown
    }
}

public extension WordsAudience {
    /// What is left of the answer about today's partner once everybody else is
    /// counted: never "only me" or "you both" about words somebody else may read.
    func counting(_ people: PeopleAudience) -> WordsAudience { people == .partnerOnly ? self : .unsure }
}
