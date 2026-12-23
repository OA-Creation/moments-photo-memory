import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// The line under the chapter in the viewer: synthetic photos, no iCloud.
@MainActor
final class MacPhotoAudienceTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "MacPhotoAudience-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeSharing(_ phase: SharingController.Phase, in container: ModelContainer) throws -> SharingController {
        let sharing = SharingController(phonePushOnly: false)
        sharing.testConfigureLifecycleState(
            container: container, settingsStore: try SyncStateStore(folder: folder),
            settings: SyncStateStore.Settings(role: .participant, zoneOwnerName: "owner"), phase: phase
        )
        sharing.testSetSyncedSharedTripIDs(["shared"])
        return sharing
    }

    func testTheLineFollowsTheChapterAndTheSharedZone() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let shared = Trip(id: "shared", name: "Synthetic lake"), own = Trip(id: "own", name: "Synthetic weekend")
        context.insert(shared); context.insert(own)
        let ours = MediaItem(id: "ours", trip: shared), mine = MediaItem(id: "mine", trip: own)
        context.insert(ours); context.insert(mine)
        try context.save()
        let sharing = try makeSharing(.shared(isOwner: false), in: container)
        func line(_ item: MediaItem, sent: Set<String>? = []) -> PhotoAudience? {
            MacPhotoAudience.resolve(photos: [item], sharing: sharing, sentPhotoIDs: sent, saysOnlyMe: true)
        }

        sharing.testSetSharedZone(photoIDs: ["ours"], hasRead: false)
        XCTAssertNil(line(ours)); XCTAssertNil(line(mine))
        sharing.testSetSharedZone(photoIDs: ["ours"], hasRead: true)
        XCTAssertEqual(line(ours), .bothOfUs)
        XCTAssertEqual(line(mine), .onlyMe)
        XCTAssertNil(MacPhotoAudience.resolve(photos: [mine], sharing: sharing, sentPhotoIDs: []), "the app does not say it")
        XCTAssertEqual(MacPhotoAudience.resolve(photos: [ours], sharing: sharing, sentPhotoIDs: []), .bothOfUs)
        XCTAssertNil(line(mine, sent: ["mine"]), "a copy is in Daily")
        XCTAssertNil(line(mine, sent: nil), "a post cannot be traced")
        sharing.testSetSharedZone(photoIDs: ["ours", "mine"], hasRead: true)
        XCTAssertNil(line(mine), "taken out here, still in the zone")
        XCTAssertNil(MacPhotoAudience.resolve(photos: [mine], sharing: nil, sentPhotoIDs: []))

        sharing.testSetSharedZone(photoIDs: ["ours"], hasRead: true)
        sharing.testSetSharesInAnotherAccount(true)
        XCTAssertNil(line(mine), "an earlier account's share may still hold it")
        XCTAssertEqual(line(ours), .bothOfUs)
    }

    /// A circle can bring an own post in another engine than the shared zone.
    func testAPostThatArrivesTakesTheLineBack() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let mine = MediaItem(id: "mine", trip: Trip(id: "own", name: "Synthetic weekend"))
        container.mainContext.insert(mine)
        try container.mainContext.save()
        let store = LibraryStore()
        store.start(context: container.mainContext)
        let sharing = try makeSharing(.shared(isOwner: false), in: container)
        sharing.testSetSharedZone(photoIDs: [], hasRead: true)
        let sent = DailySentPhotos.Answer(ids: [], revision: store.dailyMomentRevision)
        func line() -> PhotoAudience? {
            MacPhotoAudience.resolve(
                photos: [mine], sharing: sharing, sentPhotoIDs: sent.photoIDs(at: store.dailyMomentRevision), saysOnlyMe: true
            )
        }
        XCTAssertEqual(line(), .onlyMe)
        let engineContext = ModelContext(container)
        engineContext.insert(DailyMoment(id: "p1", circleID: "circle-a", authorAccountID: MomentsAccount.localID))
        try engineContext.save()
        XCTAssertNil(line(), "read before the post came")
    }

    func testWithoutSharingThereIsNoLine() throws {
        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let sharing = try makeSharing(.notShared, in: container)
        sharing.testSetSharedZone(photoIDs: [], hasRead: true)
        XCTAssertNil(MacPhotoAudience.resolve(photos: [MediaItem(id: "mine")], sharing: sharing, sentPhotoIDs: []))
    }
}
