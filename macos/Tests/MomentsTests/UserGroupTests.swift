import Foundation
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class UserGroupTests: XCTestCase {
    func testLibraryPhotoSegmentStillHidesScreenshots() {
        let screenshot = MediaItem(id: "synthetic-screenshot", kind: .photo, isScreenshot: true)
        let photo = MediaItem(id: "synthetic-photo", kind: .photo)
        var criteria = LibraryFilterCriteria.default
        criteria.mediaType = .photo
        XCTAssertEqual(LibraryFilterEngine.filteredItems([screenshot, photo], by: criteria).map(\.id), ["synthetic-photo"])
    }

    func testDayKeysUseTheLocalCalendarDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let date = calendar.date(from: DateComponents(year: 2024, month: 1, day: 10, hour: 23))!
        XCTAssertEqual(UserGroupRuleSet.localDayKey(for: date, calendar: calendar), "2024-01-10")

        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let shanghaiDate = calendar.date(from: DateComponents(year: 2024, month: 1, day: 10, hour: 1))!
        XCTAssertEqual(UserGroupRuleSet.localDayKey(for: shanghaiDate, calendar: calendar), "2024-01-10")
    }

    func testPlaceAndTripFiltersMatchIDsOnly() {
        let place = Place(id: "place-id", name: "Display name")
        let trip = Trip(id: "trip-id", name: "Trip name")
        let item = MediaItem(id: "item", place: place, trip: trip)

        var libraryCriteria = LibraryFilterCriteria.default
        libraryCriteria.placeID = place.id
        XCTAssertEqual(LibraryFilterEngine.filteredItems([item], by: libraryCriteria).map(\.id), [item.id])
        libraryCriteria.placeID = place.name
        XCTAssertTrue(LibraryFilterEngine.filteredItems([item], by: libraryCriteria).isEmpty)
        libraryCriteria.placeID = nil
        libraryCriteria.tripKey = trip.id
        XCTAssertEqual(LibraryFilterEngine.filteredItems([item], by: libraryCriteria).map(\.id), [item.id])
        libraryCriteria.tripKey = trip.name
        XCTAssertTrue(LibraryFilterEngine.filteredItems([item], by: libraryCriteria).isEmpty)
    }

    func testOnlyOwnerCanDeleteAndItemsMayBelongToSeveralGroups() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "media-1")
        let first = UserGroup(id: "group-1", name: "First")
        let second = UserGroup(id: "group-2", name: "Second")
        context.insert(item); context.insert(first); context.insert(second)
        context.insert(UserGroupItem(groupID: first.id, mediaID: item.id))
        context.insert(UserGroupItem(groupID: second.id, mediaID: item.id))
        try context.save()

        XCTAssertTrue(UserGroupRuleEngine.canDelete(first, accountID: MomentsAccount.localID))
        XCTAssertFalse(UserGroupRuleEngine.canDelete(UserGroup(name: "Partner", ownerAccountID: "partner"), accountID: MomentsAccount.localID))
        let memberships = try context.fetch(FetchDescriptor<UserGroupItem>())
        XCTAssertEqual(Set(memberships.filter { (row: UserGroupItem) -> Bool in row.mediaID == item.id }.map(\.groupID)), [first.id, second.id])
    }

    func testFrozenSchemaV4StoreMigratesToV5() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "moments-v4-v5-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeURL = folder.appending(path: "Moments.store")
        defer { try? FileManager.default.removeItem(at: folder) }

        let legacy = try MomentsPersistence.makeV4Container(url: storeURL)
        let oldContext = legacy.mainContext
        oldContext.insert(SchemaV4.MediaItem(id: "frozen-v4-item", title: "Synthetic V4 item"))
        try oldContext.save()

        let current = try MomentsPersistence.makeContainer(url: storeURL)
        let items = try current.mainContext.fetch(FetchDescriptor<MediaItem>())
        XCTAssertEqual(items.map(\.id), ["frozen-v4-item"])
        XCTAssertTrue(try current.mainContext.fetch(FetchDescriptor<UserGroup>()).isEmpty)
    }
}
