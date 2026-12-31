import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The chapters that "Bring from my chapter…" lists. What of them may go is in
/// `FriendWordsOfferTests`, the page's steps in `FriendBringFlowTests`
/// (MomentsCore).
@MainActor
final class FriendOwnLibraryTests: XCTestCase {
    func testOnlyChaptersWithPhotosTheNewestFirst() async throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        let start = Date(timeIntervalSince1970: 1_777_912_200)
        func chapter(_ id: String, days: Double, photos: [(String, MediaKind, Bool)]) {
            let trip = Trip(id: id, name: "Chapter \(id)")
            container.mainContext.insert(trip)
            for (index, photo) in photos.enumerated() {
                let taken: Date = start.addingTimeInterval(days * 86_400 + Double(index) * 60)
                let item = MediaItem(id: photo.0, captureDate: taken, kind: photo.1, width: 640, height: 480, title: "", updatedAt: taken)
                if photo.2 { item.deletedAt = taken }
                container.mainContext.insert(item)
                trip.items.append(item)
            }
        }
        chapter("old", days: 0, photos: [("a", .photo, false), ("film", .video, false), ("gone", .photo, true)])
        chapter("new", days: 9, photos: [("b", .photo, false)])
        chapter("empty", days: 20, photos: [])
        chapter("deleted", days: 30, photos: [("c", .photo, true)])
        try container.mainContext.save()

        let rows: [FriendOwnChapters.Row] = await FriendOwnChapters.all(in: container)
        XCTAssertEqual(rows.map(\.id), ["new", "old"])
        XCTAssertEqual(rows.last?.items, [.init(id: "a", isVideo: false), .init(id: "film", isVideo: true)])
        let listed: [FriendBringTools.Chapter] = FriendOwnChapters.listed(rows) { (row: FriendOwnChapters.Row) -> String in row.name }
        XCTAssertEqual(listed.map(\.title), ["Chapter new", "Chapter old"])
        XCTAssertEqual(listed.map(\.cover), ["b", "a"], "Without a chosen cover it is the first photo")
    }
}
