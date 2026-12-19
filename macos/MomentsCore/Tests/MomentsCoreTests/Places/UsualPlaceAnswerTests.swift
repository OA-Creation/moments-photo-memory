import Foundation
import XCTest
@testable import MomentsCore

/// "Other…" › a usual place in the chapter question (owner, 2026-12-19,
/// option A). All places are synthetic.
final class UsualPlaceAnswerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_766_000_000)
    private let site = GeoPoint(latitude: 12.0, longitude: 34.0)

    func testTheChoicesAreThePlaceBooksOwnRoles() {
        XCTAssertEqual(UsualPlaceAnswer.roles, [.work, .home, .notTrip])
        XCTAssertTrue(UsualPlaceAnswer.roles.allSatisfy(PlaceRole.allCases.contains))
    }

    /// Older versions decode the whole book with `try?`: one role they do
    /// not know reads as an empty book, which they would save over the
    /// person's places. The roles are the five every version knows.
    func testNoRoleWasAdded() {
        XCTAssertEqual(PlaceRole.allCases.map(\.rawValue), ["home", "homeTown", "work", "formerWork", "notTrip"])
    }

    func testEachChoiceRecordsItsRole() {
        for role in UsualPlaceAnswer.roles {
            var book = KnownPlaceBook()
            let place = UsualPlaceAnswer.record(role, name: "Synthetic Bay", centre: site, in: &book, now: now)
            XCTAssertEqual(place?.role, role)
            XCTAssertEqual(book.places.map(\.role), [role])
            XCTAssertEqual(book.places.first?.name, "Synthetic Bay")
            XCTAssertEqual(book.coordinates, [site], "the trip finder reads the place from now on")
        }
    }

    func testARoleNotOfferedRecordsNothing() {
        var book = KnownPlaceBook()
        for role in PlaceRole.allCases where !UsualPlaceAnswer.roles.contains(role) {
            XCTAssertNil(UsualPlaceAnswer.record(role, name: "Synthetic Bay", centre: site, in: &book, now: now))
        }
        XCTAssertEqual(book, KnownPlaceBook())
    }

    func testAWorkSiteRenamesAPlaceAlreadyThere() {
        var book = KnownPlaceBook()
        book.rememberNotTrip(name: "Old name", centre: site, now: now)
        let near = GeoPoint(latitude: site.latitude + 0.05, longitude: site.longitude)
        UsualPlaceAnswer.record(.work, name: "Synthetic Bay", centre: near, in: &book, now: now)
        XCTAssertEqual(book.places.count, 1, "the same place, not a second one")
        XCTAssertEqual(book.places.first?.role, .work)
        XCTAssertEqual(book.places.first?.name, "Synthetic Bay")
    }

    func testNotATripLeavesANamedPlaceAsItIs() {
        var book = KnownPlaceBook()
        book.add(KnownPlace(name: "Office", role: .work, centre: site, addedAt: now))
        UsualPlaceAnswer.record(.notTrip, name: "Synthetic Bay", centre: site, in: &book, now: now)
        XCTAssertEqual(book.places.map(\.role), [.work])
        XCTAssertEqual(book.places.map(\.name), ["Office"])
    }

    /// The book as 1.1.0 and older read it: every field they know, the
    /// roles they know, decoded the way `KnownPlaceBook.decode` does.
    private struct OldBook: Decodable {
        enum Role: String, Decodable { case home, homeTown, work, formerWork, notTrip }
        struct Place: Decodable {
            var id: String
            var name: String
            var role: Role
            var latitude: Double
            var longitude: Double
            var since: Date?
            var until: Date?
            var addedAt: Date
        }
        var places: [Place]
        var declined: [KnownPlaceBook.Spot]
        var asked: [KnownPlaceBook.Spot]
        var livedThereDays: Int?
    }

    func testTheBookStillReadsOnTheOldShape() throws {
        var book = KnownPlaceBook()
        book.add(KnownPlace(name: "Home", role: .home, centre: GeoPoint(latitude: 1, longitude: 2), addedAt: now))
        for (offset, role) in UsualPlaceAnswer.roles.enumerated() {
            let centre = GeoPoint(latitude: site.latitude + Double(offset), longitude: site.longitude)
            UsualPlaceAnswer.record(role, name: "Place \(offset)", centre: centre, in: &book, now: now)
        }
        let stored = book.encoded()
        let old = try JSONDecoder().decode(OldBook.self, from: Data(stored.utf8))
        XCTAssertEqual(old.places.map(\.role.rawValue), ["home", "work", "home", "notTrip"])
        XCTAssertEqual(KnownPlaceBook.decode(stored), book, "nothing is lost on the way back")
    }

    func testChaptersNearThePlaceAreTheOnesKept() {
        let chapters: [String: [GeoPoint]] = [
            "november": [GeoPoint(latitude: site.latitude + 0.1, longitude: site.longitude)],
            "partly": [GeoPoint(latitude: 50, longitude: 50), GeoPoint(latitude: site.latitude, longitude: site.longitude + 0.3)],
            "far": [GeoPoint(latitude: site.latitude + 2, longitude: site.longitude)],
            "unplaced": [],
        ]
        XCTAssertEqual(UsualPlaceAnswer.chapters(near: site, among: chapters), ["november", "partly"])
    }
}
