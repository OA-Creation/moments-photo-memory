import XCTest
@testable import Moments

final class ImportReviewTests: XCTestCase {
    func testAcceptPreservesTypedPlaceAndSavesTheTypedValue() {
        XCTAssertEqual(
            ImportReviewDecisionLogic.placeAction(
                suggestedPlaceName: "Suggested place",
                typedPlaceName: " My place ",
                existingOverrideName: nil,
                existingReviewOverridePlaceID: nil
            ),
            .set("My place")
        )
    }

    func testAcceptDoesNotReplaceAnExistingPersonalPlaceOverride() {
        XCTAssertEqual(
            ImportReviewDecisionLogic.placeAction(
                suggestedPlaceName: "Suggested place",
                typedPlaceName: nil,
                existingOverrideName: "My place",
                existingReviewOverridePlaceID: nil
            ),
            .preserve
        )
    }

    func testAcceptCanRefreshItsOwnPreviousSuggestion() {
        XCTAssertEqual(
            ImportReviewDecisionLogic.placeAction(
                suggestedPlaceName: "New suggestion",
                typedPlaceName: nil,
                existingOverrideName: "Old suggestion",
                existingReviewOverridePlaceID: "Old suggestion"
            ),
            .set("New suggestion")
        )
    }

    /// The To review list and its sidebar badge drop a photo once it is handled.
    func testHandledItemNoLongerNeedsReview() {
        let item = MediaItem(id: "synthetic-review")
        item.importReviewReasonsRaw = ImportReviewReason.missingLocation.rawValue
        XCTAssertTrue(item.needsImportReview)

        item.importDecision = .accepted
        XCTAssertFalse(item.needsImportReview)

        item.importDecision = .pending
        XCTAssertTrue(item.needsImportReview)

        item.importReviewReasonsRaw = nil
        XCTAssertFalse(item.needsImportReview)
    }
}
