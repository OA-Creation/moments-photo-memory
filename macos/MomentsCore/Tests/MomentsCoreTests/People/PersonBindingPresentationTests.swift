import Foundation
import MomentsCore
import XCTest

final class PersonBindingPresentationTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_750_000_000)

    func testGroupsPartnerAndOtherPeopleAndExcludesSelf() throws {
        let people: [PersonBindingPersonSummary] = [
            PersonBindingPersonSummary(id: "p-me", name: "Taylor", relation: .kind(.me), photoCount: 40),
            PersonBindingPersonSummary(id: "p-partner", name: "Alex", relation: .kind(.partner), photoCount: 30),
            PersonBindingPersonSummary(id: "p-friend", name: "Sam", relation: .kind(.friend), photoCount: 15),
            PersonBindingPersonSummary(id: "p-mom", name: "Robin", relation: .kind(.mother), photoCount: 10),
        ]
        let circles: [PersonBindingCircleSummary] = [
            PersonBindingCircleSummary(id: "c-family", name: "Family"),
            PersonBindingCircleSummary(id: "c-friends", name: "Friends"),
        ]

        var bindings = PersonRecipientBindings()
        bindings = try bindings.setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: true, for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let model = PersonBindingListModel.build(people: people, circles: circles, bindings: bindings)

        XCTAssertEqual(model.boundCount, 2)
        XCTAssertFalse(model.isEmpty)
        XCTAssertEqual(model.partnerRows.map(\.personID), ["p-partner"])
        XCTAssertTrue(model.partnerRows[0].canEnableAutoSend)
        XCTAssertTrue(model.partnerRows[0].effectiveAutoSend)

        XCTAssertEqual(model.otherRows.map(\.personID), ["p-friend"])
        XCTAssertFalse(model.otherRows[0].canEnableAutoSend)
        XCTAssertFalse(model.otherRows[0].effectiveAutoSend)
        XCTAssertEqual(model.otherRows[0].targetCircleName, "Friends")

        XCTAssertEqual(model.bindablePeople.map(\.id), ["p-partner", "p-friend", "p-mom"])
        XCTAssertFalse(model.bindablePeople.contains(where: { $0.id == "p-me" }))
        XCTAssertEqual(model.unboundBindablePeople.map(\.id), ["p-mom"])

        XCTAssertEqual(model.targetOptions.map(\.target), [.partner, .circle("c-family"), .circle("c-friends")])
        XCTAssertFalse(PersonBindingListModel.canBind(personID: "p-me", in: people))
        XCTAssertTrue(PersonBindingListModel.canBind(personID: "p-partner", in: people))
        XCTAssertTrue(PersonBindingListModel.canBind(personID: "p-mom", in: people))
    }

    func testPartnerBoundToCircleMovesToOtherRowsWithoutAutoSend() throws {
        let people = [
            PersonBindingPersonSummary(id: "p-partner", name: "Alex", relation: .kind(.partner), photoCount: 20),
        ]
        let circles = [
            PersonBindingCircleSummary(id: "c-friends", name: "Friends"),
        ]
        let bindings = try PersonRecipientBindings().setting(
            .circle("c-friends"),
            autoSend: true,
            for: "p-partner",
            relation: .kind(.partner),
            updatedAt: t0
        )

        let model = PersonBindingListModel.build(people: people, circles: circles, bindings: bindings)
        XCTAssertTrue(model.partnerRows.isEmpty)
        XCTAssertEqual(model.otherRows.map(\.personID), ["p-partner"])
        XCTAssertFalse(model.otherRows[0].canEnableAutoSend)
        XCTAssertFalse(model.otherRows[0].effectiveAutoSend)
        XCTAssertFalse(PersonBindingListModel.canToggleAutoSend(for: bindings.binding(for: "p-partner"), relation: .kind(.partner)))
    }

    func testEmptyBindingsReturnsAllBindablePeopleSortedPartnerFirst() {
        let people = [
            PersonBindingPersonSummary(id: "p-friend", name: "Sam", relation: .kind(.friend), photoCount: 50),
            PersonBindingPersonSummary(id: "p-me", name: "Taylor", relation: .kind(.me), photoCount: 90),
            PersonBindingPersonSummary(id: "p-partner", name: "Alex", relation: .kind(.partner), photoCount: 10),
        ]
        let model = PersonBindingListModel.build(people: people, circles: [], bindings: PersonRecipientBindings())
        XCTAssertTrue(model.isEmpty)
        XCTAssertEqual(model.unboundBindablePeople.map(\.id), ["p-partner", "p-friend"])
        XCTAssertEqual(model.targetOptions.map(\.target), [.partner])
    }

    func testCanBindFailsClosedForUnknownPersonID() {
        let people = [
            PersonBindingPersonSummary(id: "p-partner", name: "Alex", relation: .kind(.partner), photoCount: 10),
        ]
        XCTAssertFalse(PersonBindingListModel.canBind(personID: "p-unknown", in: people))
        XCTAssertFalse(PersonBindingListModel.canBind(personID: "p-unknown", in: []))
        XCTAssertTrue(PersonBindingListModel.canBind(personID: "p-partner", in: people))
    }

    func testDuplicatePersonIDsDoNotCrashAndKeepFirstEntry() throws {
        let people = [
            PersonBindingPersonSummary(id: "p-partner", name: "Alex", relation: .kind(.partner), photoCount: 20),
            PersonBindingPersonSummary(id: "p-partner", name: "Alex Duplicate", relation: .kind(.friend), photoCount: 5),
            PersonBindingPersonSummary(id: "p-friend", name: "Sam", relation: .kind(.friend), photoCount: 10),
            PersonBindingPersonSummary(id: "p-friend", name: "Sam Duplicate", relation: .kind(.mother), photoCount: 2),
        ]
        let circles = [PersonBindingCircleSummary(id: "c-friends", name: "Friends")]
        var bindings = try PersonRecipientBindings().setting(.partner, autoSend: true, for: "p-partner", relation: .kind(.partner), updatedAt: t0)
        bindings = try bindings.setting(.circle("c-friends"), autoSend: false, for: "p-friend", relation: .kind(.friend), updatedAt: t0)

        let model = PersonBindingListModel.build(people: people, circles: circles, bindings: bindings)
        XCTAssertEqual(model.partnerRows.map(\.personName), ["Alex"])
        XCTAssertEqual(model.otherRows.map(\.personName), ["Sam"])
        XCTAssertEqual(model.bindablePeople.map(\.id), ["p-partner", "p-friend"])
    }
}
