import Foundation

/// The keys of the People answers kept with the library's decisions (see
/// `LibraryDecisionKeys`). They live apart from the People screens so the
/// decisions code, which the iPhone app shares, can name them without the
/// Mac's People code. Each value is stored data: never change one.
enum PeopleDecisionKeys {
    static let groups = "moments.people.groups"
    static let groupMembers = "moments.people.groupMembers"
    static let groupsSeeded = "moments.people.groupsSeeded"
    static let keepSeparate = "moments.people.keepSeparate"
    static let keyFaces = "moments.people.keyFaces"
    static let questions = "moments.people.questions"
    static let declinedPairs = "moments.people.declinedPairs"
    static let sameCards = "moments.people.sameCards"
    static let groupingVersion = "moments.people.groupingVersion"
    static let relations = "moments.people.relations"
    static let relationsInferred = "moments.people.relationsInferred"
    static let recipientBindings = "moments.people.recipientBindings"
}
