import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

/// Settings › Sharing & iCloud lists the chapters `ShareableChapterRule`
/// allows, automatic ("suggestion") chapters included.
@MainActor
final class ShareableTripsTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Schema(versionedSchema: SchemaV14.self), configurations: [config])
        context = ModelContext(container)
    }

    override func tearDown() {
        context = nil
        container = nil
    }

    private func trip(_ id: String, status: String?, owners: [String?]) -> Trip {
        let trip = Trip(id: id, name: id, startDate: nil, endDate: nil, suggestionStatusRaw: status)
        context.insert(trip)
        for (index, owner) in owners.enumerated() {
            let item = MediaItem(id: "\(id)-\(index)")
            item.ownerAccountID = owner
            context.insert(item)
            item.trip = trip
        }
        return trip
    }

    func testAutomaticChapterWithOwnPhotosIsListed() throws {
        let auto = trip("auto", status: "suggestion", owners: [MomentsAccount.localID])
        XCTAssertTrue(auto.isSuggestion)
        let manual = trip("manual", status: nil, owners: [MomentsAccount.localID])
        let partnerOnly = trip("partner", status: "suggestion", owners: ["partner-account"])
        let empty = trip("empty", status: "suggestion", owners: [])
        let mixed = trip("mixed", status: "confirmed", owners: ["partner-account", MomentsAccount.localID])
        try context.save()

        let listed = SharingChapterSelectionPresentation.shareableTrips([auto, manual, partnerOnly, empty, mixed]).map(\.id)
        XCTAssertEqual(listed, ["auto", "manual", "mixed"])
    }

    func testPreselectedAutomaticChapterCountsAsChosenAndInvitesDirectly() throws {
        let auto = trip("auto", status: "suggestion", owners: [MomentsAccount.localID])
        let other = trip("other", status: "suggestion", owners: [MomentsAccount.localID])
        try context.save()

        let ownIDs = SharingChapterSelectionPresentation.shareableTrips([auto, other]).map(\.id)
        let chosen: Set<String> = ["auto"]
        XCTAssertEqual(SharingChapterSelectionPresentation.chosenOwnIDs(ownTripIDs: ownIDs, chosen: chosen), ["auto"])
        XCTAssertEqual(SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: ownIDs, chosen: chosen), "auto")
    }
}
