import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Edits of versions from a device whose clock is ahead are still the later ones.
@MainActor
final class EditStampAppTests: XCTestCase {
    private let ahead = Date(timeIntervalSinceNow: 3_600)

    func testEditsOfALaterVersionAreLaterStill() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let item = MediaItem(id: "photo", updatedAt: ahead)
        let trip = Trip(id: "trip", name: "Trip", updatedAt: ahead)
        let memory = Memory(text: "first", author: .me, authorAccountID: MomentsAccount.localID, updatedAt: ahead, mediaItem: item)
        context.insert(item)
        context.insert(trip)
        context.insert(memory)
        let revision = MemoryRevision(memoryID: memory.id, text: "earlier", editedBy: MomentsAccount.localID, baseRevision: 1, memory: memory)
        context.insert(revision)
        try context.save()

        ConflictRevisionStore.restore(revision, into: memory, in: context)
        item.setFavorite(true, context: context)
        XCTAssertTrue(PhotoInfoEditing.renameTrip(trip, to: "Renamed"))

        XCTAssertEqual(memory.text, "earlier")
        for stamp in [memory.updatedAt, item.updatedAt, trip.updatedAt] { XCTAssertGreaterThan(stamp, ahead) }
    }
}
