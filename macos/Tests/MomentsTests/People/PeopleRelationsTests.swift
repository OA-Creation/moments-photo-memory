import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Who someone is to whoever uses this Mac: "me", the sweetheart, family,
/// friends. Every name, face and ID here is synthetic.
@MainActor
final class PeopleRelationsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    /// Held for the whole test: a ModelContext whose container is released crashes.
    private var container: ModelContainer?

    override func setUp() {
        super.setUp()
        suiteName = "PeopleRelationsTests-\(UUID().uuidString)"
        defaults = temporaryDefaults(suiteName)
    }

    override func tearDown() {
        defaults = nil
        container = nil
        super.tearDown()
    }

    private func face(_ id: String, photo: String, personID: String) -> FaceObservation {
        FaceObservation(
            id: id,
            mediaID: photo,
            rect: (0.1, 0.1, 0.2, 0.2),
            embedding: Data(repeating: 0, count: 8 * MemoryLayout<Float>.size),
            cropData: Data([1, 2, 3]),
            quality: 0.8,
            personID: personID,
            confirmed: true,
            assignmentSource: "user"
        )
    }

    /// `count` photos, each with one face of the person.
    private func faces(_ personID: String, count: Int) -> [FaceObservation] {
        (1...count).map { (index: Int) -> FaceObservation in face("\(personID)-face-\(index)", photo: "\(personID)-\(index)", personID: personID) }
    }

    // MARK: The row of faces

    func testTheRowShowsMeFirstThenTheSweetheartThenMostPhotos() {
        let me = Person(id: "me", name: "Robin")
        let sweetheart = Person(id: "sweetheart", name: "Kai")
        let mum = Person(id: "mum", name: "Mum")
        let friend = Person(id: "friend", name: "Lee")
        let all: [FaceObservation] = faces("me", count: 2) + faces("sweetheart", count: 3) + faces("mum", count: 9) + faces("friend", count: 5)
        var itemsByID: [String: MediaItem] = [:]
        for face in all { itemsByID[face.mediaID] = MediaItem(id: face.mediaID) }
        PeopleRelationStore.set(.kind(.partner), for: "sweetheart", defaults: defaults)
        PeopleRelationStore.set(.kind(.me), for: "me", defaults: defaults)
        PeopleRelationStore.set(.kind(.friend), for: "friend", defaults: defaults)

        let entries: [PeopleStripEntry] = PeopleStrip.entries(faces: all, people: [mum, friend, sweetheart, me], itemsByID: itemsByID, decisions: defaults)

        XCTAssertEqual(entries.map(\.id), ["person.me", "person.sweetheart", "person.mum", "person.friend"], "Me, the sweetheart, then by photos however few the two of you have")
        XCTAssertEqual(entries.last?.relation, .kind(.friend))
        XCTAssertNil(entries[2].relation)
        // Hovering a face with a relation says it; one without says what a click does.
        XCTAssertEqual(LibraryPeopleStrip.tooltip(entries[3]), "Lee · " + PeopleRelationStore.label(.kind(.friend)))
        let mumName: String = "Mum"
        XCTAssertEqual(LibraryPeopleStrip.tooltip(entries[2]), String(localized: "Show photos of \(mumName)"))
    }

    // MARK: Keeping relations

    func testMeAndTheSweetheartMoveWhenGivenToSomeoneElse() {
        PeopleRelationStore.set(.kind(.me), for: "a", defaults: defaults)
        PeopleRelationStore.set(.kind(.partner), for: "b", defaults: defaults)
        PeopleRelationStore.set(.kind(.me), for: "c", defaults: defaults)
        let relations: PersonRelations = PeopleRelationStore.relations(defaults)
        XCTAssertEqual(relations.personID(for: .me), "c")
        XCTAssertNil(relations.relation(of: "a"))
        XCTAssertEqual(relations.personID(for: .partner), "b")
        // Only opaque IDs and the relation's stored form are kept.
        XCTAssertEqual(defaults.dictionary(forKey: PeopleRelationStore.key) as? [String: String], ["b": "partner", "c": "me"])
        PeopleRelationStore.set(nil, for: "b", defaults: defaults)
        PeopleRelationStore.set(nil, for: "c", defaults: defaults)
        XCTAssertNil(defaults.object(forKey: PeopleRelationStore.key), "Nothing left: nothing kept")
    }

    func testANewNameThatIsARelationWordGivesThatRelation() {
        XCTAssertTrue(PeopleRelationStore.noteNamed(personID: "a", name: "我", defaults: defaults))
        XCTAssertFalse(PeopleRelationStore.noteNamed(personID: "b", name: "我", defaults: defaults), "Somebody else is already me")
        XCTAssertTrue(PeopleRelationStore.noteNamed(personID: "c", name: "妈妈", defaults: defaults))
        XCTAssertFalse(PeopleRelationStore.noteNamed(personID: "d", name: "Robin", defaults: defaults))
        let relations: PersonRelations = PeopleRelationStore.relations(defaults)
        XCTAssertEqual(relations.relation(of: "a"), .kind(.me))
        XCTAssertNil(relations.relation(of: "b"))
        XCTAssertEqual(relations.relation(of: "c"), .kind(.mother))
    }

    func testMergingTwoPeopleKeepsARelation() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        let older = Person(id: "older", name: "Kai")
        let newer = Person(id: "newer", name: "Kai")
        context.insert(older)
        context.insert(newer)
        let moved = face("f1", photo: "p1", personID: "newer")
        context.insert(moved)
        PeopleRelationStore.set(.kind(.partner), for: "newer", defaults: defaults)

        PeopleStoreActions.merge(sourceID: "newer", into: "older", people: [older, newer], observations: [moved], context: context, defaults: defaults)

        let relations: PersonRelations = PeopleRelationStore.relations(defaults)
        XCTAssertEqual(relations.personID(for: .partner), "older", "The person kept is the sweetheart now")
        XCTAssertNil(relations.relation(of: "newer"))
    }

    func testReconcileDropsPeopleWhoAreGoneAndReadsOldNamesOnce() {
        let me = Person(id: "me", name: "我")
        let mum = Person(id: "mum", name: "妈妈")
        let friend = Person(id: "friend", name: "Lee")
        PeopleRelationStore.set(.kind(.friend), for: "gone", defaults: defaults)

        XCTAssertFalse(PeopleRelationStore.reconcile(people: [], defaults: defaults), "Nobody yet: nothing is dropped")
        XCTAssertEqual(PeopleRelationStore.relations(defaults).relation(of: "gone"), .kind(.friend))

        XCTAssertTrue(PeopleRelationStore.reconcile(people: [me, mum, friend], defaults: defaults))
        var relations: PersonRelations = PeopleRelationStore.relations(defaults)
        XCTAssertNil(relations.relation(of: "gone"))
        XCTAssertEqual(relations.relation(of: "me"), .kind(.me), "People named before relations existed get what their name says")
        XCTAssertEqual(relations.relation(of: "mum"), .kind(.mother))
        XCTAssertNil(relations.relation(of: "friend"))

        // Once only: a relation taken off afterwards stays off.
        PeopleRelationStore.set(nil, for: "mum", defaults: defaults)
        XCTAssertFalse(PeopleRelationStore.reconcile(people: [me, mum, friend], defaults: defaults))
        relations = PeopleRelationStore.relations(defaults)
        XCTAssertNil(relations.relation(of: "mum"))
    }

    // MARK: The names next to what each of you writes

    func testAuthorNamesFollowTheMarkedPeopleAndComeBack() {
        let me = Person(id: "me", name: "Robin")
        let sweetheart = Person(id: "sweetheart", name: "Kai")
        defaults.set("Typed partner", forKey: AuthorNames.partnerNameKey)

        // Nobody marked: what was typed stays.
        AuthorNamesFollowPeople.apply(people: [me, sweetheart], relations: PersonRelations(), defaults: defaults)
        XCTAssertNil(defaults.string(forKey: AuthorNames.myNameKey))
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Typed partner")
        XCTAssertEqual(AuthorNames.label(isOwn: true, defaults: defaults), String(localized: "Me"))

        var relations = PersonRelations().setting(.kind(.me), for: "me").setting(.kind(.partner), for: "sweetheart")
        AuthorNamesFollowPeople.apply(people: [me, sweetheart], relations: relations, defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: true, defaults: defaults), "Robin")
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Kai")

        // Renamed in the photos: the names follow.
        sweetheart.name = "宝宝"
        AuthorNamesFollowPeople.apply(people: [me, sweetheart], relations: relations, defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "宝宝")

        // Nobody marked any more: what was there before comes back.
        relations = PersonRelations()
        AuthorNamesFollowPeople.apply(people: [me, sweetheart], relations: relations, defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Typed partner")
        XCTAssertEqual(AuthorNames.label(isOwn: true, defaults: defaults), String(localized: "Me"))
        XCTAssertNil(defaults.object(forKey: AuthorNamesFollowPeople.savedMyNameKey))
        XCTAssertNil(defaults.object(forKey: AuthorNamesFollowPeople.savedPartnerNameKey))
        XCTAssertNil(defaults.object(forKey: AuthorNamesFollowPeople.mirroredMyNameKey))
        XCTAssertNil(defaults.object(forKey: AuthorNamesFollowPeople.mirroredPartnerNameKey))

        // A hidden person is nobody's name.
        let hidden = Person(id: "hidden", name: "Zed", hidden: true)
        AuthorNamesFollowPeople.apply(people: [hidden], relations: PersonRelations().setting(.kind(.me), for: "hidden"), defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: true, defaults: defaults), String(localized: "Me"))
    }

    func testANameTypedInAMemoryBookStaysUntilThePersonChanges() {
        let sweetheart = Person(id: "sweetheart", name: "Kai")
        let relations = PersonRelations().setting(.kind(.partner), for: "sweetheart")
        AuthorNamesFollowPeople.apply(people: [sweetheart], relations: relations, defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Kai")

        // The memory book's name field writes the same setting.
        defaults.set("Kai the Brave", forKey: AuthorNames.partnerNameKey)
        AuthorNamesFollowPeople.apply(people: [sweetheart], relations: relations, defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "Kai the Brave", "Nothing new about the person: the typed name stands")

        sweetheart.name = "宝宝"
        AuthorNamesFollowPeople.apply(people: [sweetheart], relations: relations, defaults: defaults)
        XCTAssertEqual(AuthorNames.label(isOwn: false, defaults: defaults), "宝宝", "Renamed in the photos: the newer change")
    }

    // MARK: Search

    func testSearchFindsPeopleByTheirRelation() {
        let lee = Person(id: "lee", name: "Lee")
        let mum = Person(id: "mum", name: "Mum")
        let flatmate = Person(id: "flat", name: "Sam")
        let hidden = Person(id: "zed", name: "Zed", hidden: true)
        let relations = PersonRelations()
            .setting(.kind(.bestFriend), for: "lee")
            .setting(.kind(.mother), for: "mum")
            .setting(.custom("室友"), for: "flat")
            .setting(.kind(.friend), for: "zed")

        let words: [String: [String]] = PeopleRelationStore.searchWords(people: [lee, mum, flatmate, hidden], relations: relations)

        XCTAssertEqual(words["lee"]?.first, "Lee", "The name comes first")
        XCTAssertTrue(words["lee"]?.contains("闺蜜") == true)
        XCTAssertTrue(words["lee"]?.contains("朋友") == true, "A best friend is found as a friend")
        XCTAssertTrue(words["mum"]?.contains("家人") == true)
        XCTAssertTrue(words["flat"]?.contains("室友") == true)
        XCTAssertNil(words["zed"], "Hidden people are not searched")

        let before: Int = PeopleRelationStore.searchKey(people: [lee, mum], relations: relations)
        let after: Int = PeopleRelationStore.searchKey(people: [lee, mum], relations: relations.setting(nil, for: "lee"))
        XCTAssertNotEqual(before, after, "A changed relation reads the people again")
    }

    // MARK: Who is this?

    func testWhoIsThisListsTheLikelyPeopleThenTheRowsOrder() {
        let me = Person(id: "me", name: "Robin")
        let sweetheart = Person(id: "sweetheart", name: "Kai")
        let mum = Person(id: "mum", name: "Mum")
        let lee = Person(id: "lee", name: "Lee")
        let ana = Person(id: "ana", name: "Ana")
        let relations = PersonRelations().setting(.kind(.me), for: "me").setting(.kind(.partner), for: "sweetheart")
        let counts: [String: Int] = ["me": 3, "sweetheart": 2, "mum": 40, "lee": 9, "ana": 9]

        let row: [String] = FaceMenuChoices.rowOrder(people: [lee, mum, ana, sweetheart, me], relations: relations, photoCounts: counts)
        XCTAssertEqual(row, ["me", "sweetheart", "mum", "ana", "lee"], "Me, the sweetheart, then most photos, then name")

        // Somebody named since the order was worked out goes last.
        let newcomer = Person(id: "new", name: "Zoe")
        let choices = FaceMenuChoices.split(candidates: [ana, lee, mum, me, newcomer], likelyIDs: ["lee", "gone", "mum"], rowOrder: row)
        XCTAssertEqual(choices.likely.map(\.id), ["lee", "mum"], "Closest first; anyone not offered is left out")
        XCTAssertEqual(choices.others.map(\.id), ["me", "ana", "new"])
    }

    func testWhoIsThisPutsTheClosestPeopleFirst() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        self.container = container
        let context = container.mainContext
        var photos: Set<String> = []
        func add(_ id: String, photo: String, personID: String, vector: [Float]) -> FaceObservation {
            let embedding: Data = vector.withUnsafeBufferPointer { (buffer: UnsafeBufferPointer<Float>) -> Data in Data(buffer: buffer) }
            let face = FaceObservation(
                id: id,
                mediaID: photo,
                rect: (0.1, 0.1, 0.2, 0.2),
                embedding: embedding,
                cropData: Data([1]),
                quality: 0.8,
                personID: personID,
                confirmed: true,
                assignmentSource: "user"
            )
            context.insert(face)
            if photos.insert(photo).inserted { context.insert(MediaItem(id: photo)) }
            return face
        }
        let looks: [(id: String, vector: [Float])] = [
            (id: "anna", vector: [1, 0, 0]),
            (id: "ben", vector: [0, 1, 0]),
            (id: "cleo", vector: [0.7, 0.7, 0]),
            (id: "dan", vector: [0, 0, 1]),
        ]
        for look in looks {
            context.insert(Person(id: look.id, name: look.id.capitalized))
            _ = add("\(look.id)-1", photo: "\(look.id)-photo-1", personID: look.id, vector: look.vector)
            _ = add("\(look.id)-2", photo: "\(look.id)-photo-2", personID: look.id, vector: look.vector)
        }
        // Looks like Anna, was put with Ben, and was once said not to be Cleo.
        let unsure = add("unsure", photo: "group-photo", personID: "ben", vector: [0.9, 0.3, 0.1])
        unsure.rejectedPersonIDs = "cleo"
        try context.save()
        let store = LibraryStore()
        store.start(context: context)

        let likely: [String] = store.likelyPeople(for: unsure, among: ["anna", "ben", "cleo", "dan"])

        XCTAssertEqual(likely, ["anna", "dan"], "Closest first, leaving out who it is now and who it was said not to be")
        XCTAssertEqual(store.personFaceIndex().photoCounts["anna"], 2)
        XCTAssertEqual(store.personFaceIndex().photoCounts["ben"], 3)
    }
}
