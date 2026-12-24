import MomentsCore
import XCTest
@testable import MomentsPhone

/// The lists of chapters say that one is shared, and never that only you see
/// one: another device can have shared it a moment ago. All data is synthetic.
@MainActor
final class ChapterSharingLabelTests: XCTestCase {
    private func option(shared: Bool, day: Date?) -> DailyPromotionChapterOption {
        DailyPromotionChapterOption(
            id: "chapter", name: "Winter Coast", startDate: day, endDate: day,
            isSharedWithPartner: shared, matchesCaptureDate: false, coverPhotoID: nil
        )
    }

    func testKeepingADailyPhotoPromisesNothingAboutAChapterNotKnownToBeShared() throws {
        let day = Date(timeIntervalSince1970: 949_590_000)
        let dates = try XCTUnwrap(DailyPromoteSheet.subtitle(for: option(shared: false, day: day)))
        XCTAssertFalse(dates.isEmpty)
        XCTAssertFalse(dates.contains("·"), dates)
        XCTAssertFalse(dates.contains("Only you"), dates)
        XCTAssertNil(DailyPromoteSheet.subtitle(for: option(shared: false, day: nil)))

        XCTAssertEqual(DailyPromoteSheet.subtitle(for: option(shared: true, day: day)), "\(dates) · Shared chapter")
        XCTAssertEqual(DailyPromoteSheet.subtitle(for: option(shared: true, day: nil)), "Shared chapter")
    }

    func testChoosingChaptersToShareMarksOnlyTheSharedOnes() {
        XCTAssertNil(PhoneShareChaptersPickerView.pill(isShared: false))
        XCTAssertEqual(PhoneShareChaptersPickerView.pill(isShared: true)?.text, "Shared")
        XCTAssertEqual(PhoneShareChaptersPickerView.pill(isShared: true)?.positive, true)
    }
}
