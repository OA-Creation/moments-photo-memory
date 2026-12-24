import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import Moments

@MainActor
final class MacDailyPromoteViewModelTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: Schema(versionedSchema: SchemaV13.self), configurations: [config])
    }

    func testLoadGroupsDateSuggestedChaptersResolvesFavoriteCoversAndBuildsSubtitle() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let day = Date(timeIntervalSince1970: 949_590_000) // 2000-02-03
        let earlierDay = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01

        let suggestedTrip = Trip(id: "trip-feb", name: "Winter Coast", startDate: nil, endDate: nil)
        let recentTrip = Trip(id: "trip-jan", name: "New Year Walk", startDate: earlierDay, endDate: earlierDay)
        let ownMoment = DailyMoment(
            id: "own-moment-1", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: "Warm afternoon tea."
        )
        let item1 = MediaItem(id: "p-1", captureDate: day, kind: .photo, width: 100, height: 100, source: .file, trip: suggestedTrip)
        let item2 = MediaItem(id: "p-2", captureDate: day, kind: .photo, width: 100, height: 100, source: .file, trip: suggestedTrip)
        let item3 = MediaItem(id: "p-3", captureDate: earlierDay, kind: .photo, width: 100, height: 100, source: .file, trip: recentTrip)
        [suggestedTrip, recentTrip].forEach { context.insert($0) }
        context.insert(ownMoment)
        [item1, item2, item3].forEach { context.insert($0) }
        let fav = Favorite(mediaID: item2.id, accountID: MomentsAccount.localID, isFavorite: true, mediaItem: item2)
        context.insert(fav)
        item2.favorites.append(fav)
        try context.save()

        let card = MacDailyCardItem(
            id: ownMoment.id, circleID: ownMoment.circleID, circleName: "Just us", isCoupleCircle: true,
            authorAccountID: MomentsAccount.localID, authorName: "Robin", isOwn: true,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: ownMoment.remarkText,
            isLikedByMe: false, likeCount: 0, replies: [],
            promotedMediaID: nil, promotedTripID: nil, promotedTripName: nil
        )

        let vm = MacDailyPromoteViewModel.load(
            for: card,
            sharingScope: .selectedTrips(["trip-feb"]),
            items: [item1, item2, item3],
            in: context,
            dailyCirclesEnabled: true
        )

        XCTAssertEqual(vm.picker.suggestedByDate.map(\.id), ["trip-feb"])
        XCTAssertEqual(vm.picker.recentChapters.map(\.id), ["trip-jan"])
        XCTAssertEqual(vm.picker.suggestedByDate.first?.coverPhotoID, "p-2", "Favorite photo should win as chapter cover")
        XCTAssertEqual(vm.picker.recentChapters.first?.coverPhotoID, "p-3")
        XCTAssertEqual(vm.picker.selection, .existingChapter(tripID: "trip-feb"))
        XCTAssertEqual(vm.picker.cta, .keepInChapter(name: "Winter Coast"))
        XCTAssertTrue(vm.picker.canSubmit)

        let english = Locale(identifier: "en_US")
        let shared = try XCTUnwrap(vm.subtitle(for: try XCTUnwrap(vm.picker.suggestedByDate.first), locale: english))
        XCTAssertTrue(shared.hasSuffix(" · Shared chapter"), "Subtitle should join date range and sharing scope: \(shared)")
        // Another device can have shared it a moment ago, so nothing is promised.
        let notKnownShared = try XCTUnwrap(vm.subtitle(for: try XCTUnwrap(vm.picker.recentChapters.first), locale: english))
        XCTAssertFalse(notKnownShared.isEmpty)
        XCTAssertFalse(notKnownShared.contains("·"), "only the dates: \(notKnownShared)")
        XCTAssertFalse(notKnownShared.contains("Only you"))
        let undated = DailyPromotionChapterOption(
            id: "undated", name: "Someday", startDate: nil, endDate: nil,
            isSharedWithPartner: false, matchesCaptureDate: false, coverPhotoID: nil
        )
        XCTAssertNil(vm.subtitle(for: undated, locale: english))
    }

    func testSubmitSupportsExistingChapterNewChapterAndDisabledFlagError() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let day = Date(timeIntervalSince1970: 949_590_000)

        let own1 = DailyMoment(
            id: "own-existing", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: "First photo"
        )
        let own2 = DailyMoment(
            id: "own-new", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Cafe", remarkText: "Second photo"
        )
        let trip = Trip(id: "trip-1", name: "Harbor Trip", startDate: day, endDate: day)
        context.insert(trip)
        context.insert(own1)
        context.insert(own2)
        try context.save()

        let tempPreviews = SharedPreviewFiles(folder: FileManager.default.temporaryDirectory.appendingPathComponent("MacDailyPromoteTests-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: tempPreviews.folder) }

        // Existing chapter submission.
        let vmExisting = MacDailyPromoteViewModel(
            momentID: "own-existing", displayDate: day, remarkSummary: "First photo",
            options: [DailyPromotionChapterOption(id: "trip-1", name: "Harbor Trip", startDate: day, endDate: day, matchesCaptureDate: true)]
        )
        let res1 = vmExisting.submit(in: context, previews: tempPreviews, dailyCirclesEnabled: true)
        XCTAssertEqual(res1?.tripID, "trip-1")
        XCTAssertEqual(res1?.createdNewChapter, false)
        XCTAssertNil(vmExisting.errorMessage)

        // New chapter submission with inline name validation.
        let vmNew = MacDailyPromoteViewModel(momentID: "own-new", displayDate: day, remarkSummary: "Second photo", options: [])
        XCTAssertEqual(vmNew.picker.selection, .newChapter)
        XCTAssertFalse(vmNew.picker.canSubmit)
        vmNew.picker.updateNewChapterName("  Winter Coffee  ")
        XCTAssertTrue(vmNew.picker.canSubmit)
        XCTAssertEqual(vmNew.picker.cta, .keepInChapter(name: "Winter Coffee"))

        // Flag off produces a user-visible error message without crashing.
        XCTAssertNil(vmNew.submit(in: context, previews: tempPreviews, dailyCirclesEnabled: false))
        XCTAssertNotNil(vmNew.errorMessage)

        // Flag on creates the new chapter cleanly.
        let res2 = vmNew.submit(in: context, previews: tempPreviews, dailyCirclesEnabled: true)
        XCTAssertEqual(res2?.createdNewChapter, true)
        XCTAssertNil(vmNew.errorMessage)
    }

    func testSwitchingFromNewChapterBackToExistingChapterIgnoresBlurCommit() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let day = Date(timeIntervalSince1970: 949_590_000)

        let existingTrip = Trip(id: "trip-kyoto", name: "Herbst in Kyoto", startDate: day, endDate: day)
        let ownMoment = DailyMoment(
            id: "own-switch-back", circleID: SyncModelCoding.coupleCircleID, authorAccountID: MomentsAccount.localID,
            captureDate: day, createdAt: day, placeName: "Harbor", remarkText: "Warm afternoon tea."
        )
        context.insert(existingTrip)
        context.insert(ownMoment)
        try context.save()

        let vm = MacDailyPromoteViewModel(
            momentID: ownMoment.id,
            displayDate: day,
            remarkSummary: ownMoment.remarkText,
            options: [DailyPromotionChapterOption(id: "trip-kyoto", name: "Herbst in Kyoto", startDate: day, endDate: day, matchesCaptureDate: true)]
        )

        vm.picker.selectNewChapter()
        vm.updateNewChapterNameIfExpanded("冬日小城")
        XCTAssertEqual(vm.picker.selection, .newChapter)
        XCTAssertEqual(vm.picker.cta, .keepInChapter(name: "冬日小城"))

        // Switch back to the existing chapter and simulate AppKit TextField blur/teardown commits.
        vm.picker.selectChapter(id: "trip-kyoto")
        vm.updateNewChapterNameIfExpanded("冬日小城")
        vm.updateNewChapterNameIfExpanded("冬日小城 ")

        XCTAssertEqual(vm.picker.selection, .existingChapter(tripID: "trip-kyoto"))
        XCTAssertEqual(vm.picker.cta, .keepInChapter(name: "Herbst in Kyoto"))

        let tempPreviews = SharedPreviewFiles(folder: FileManager.default.temporaryDirectory.appendingPathComponent("MacDailyPromoteSwitchTests-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: tempPreviews.folder) }

        let result = try XCTUnwrap(vm.submit(in: context, previews: tempPreviews, dailyCirclesEnabled: true))
        XCTAssertEqual(result.tripID, "trip-kyoto")
        XCTAssertFalse(result.createdNewChapter, "Should keep in the selected existing chapter instead of creating a new chapter")
    }
}
