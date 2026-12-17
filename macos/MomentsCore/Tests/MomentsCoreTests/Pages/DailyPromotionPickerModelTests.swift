import Foundation
@testable import MomentsCore
import XCTest

final class DailyPromotionPickerModelTests: XCTestCase {
    private let day1 = Date(timeIntervalSince1970: 1_764_547_200) // 2025-12-01
    private let day5 = Date(timeIntervalSince1970: 1_764_892_800) // 2025-12-05
    private let day10 = Date(timeIntervalSince1970: 1_765_324_800) // 2025-12-10
    private let nov14 = Date(timeIntervalSince1970: 1_763_078_400) // 2025-11-14
    private let nov22 = Date(timeIntervalSince1970: 1_763_769_600) // 2025-11-22

    func testGroupsDateSuggestedAndRecentChaptersWithNewestFirstAndDedup() {
        let options: [DailyPromotionChapterOption] = [
            DailyPromotionChapterOption(
                id: "c-recent-old",
                name: "Early Autumn",
                startDate: nov14,
                endDate: nov14,
                isSharedWithPartner: false,
                matchesCaptureDate: false,
                coverPhotoID: "p-old"
            ),
            DailyPromotionChapterOption(
                id: "c-sug-older",
                name: "December Walk",
                startDate: day1,
                endDate: day5,
                isSharedWithPartner: true,
                matchesCaptureDate: true,
                coverPhotoID: "p-sug-1"
            ),
            DailyPromotionChapterOption(
                id: "c-recent-new",
                name: "Ginkgo & Bookshop",
                startDate: nov14,
                endDate: nov22,
                isSharedWithPartner: true,
                matchesCaptureDate: false,
                coverPhotoID: "p-recent"
            ),
            DailyPromotionChapterOption(
                id: "c-sug-newer",
                name: "Winter Coffee Map",
                startDate: day1,
                endDate: day10,
                isSharedWithPartner: false,
                matchesCaptureDate: true,
                coverPhotoID: "p-sug-2"
            ),
            // Duplicate ID should be ignored (first occurrence preserved).
            DailyPromotionChapterOption(
                id: "c-sug-older",
                name: "Duplicate Should Be Ignored",
                startDate: day10,
                endDate: day10,
                isSharedWithPartner: false,
                matchesCaptureDate: false
            ),
            // Tie-break on missing dates by ascending trip ID.
            DailyPromotionChapterOption(
                id: "c-nodate-b",
                name: "No Date B",
                matchesCaptureDate: false
            ),
            DailyPromotionChapterOption(
                id: "c-nodate-a",
                name: "No Date A",
                matchesCaptureDate: false
            ),
        ]

        let model = DailyPromotionPickerModel(options: options)

        XCTAssertEqual(model.suggestedByDate.map(\.id), ["c-sug-newer", "c-sug-older"])
        XCTAssertEqual(model.recentChapters.map(\.id), ["c-recent-new", "c-recent-old", "c-nodate-a", "c-nodate-b"])
        XCTAssertEqual(model.suggestedByDate.last?.name, "December Walk")
        XCTAssertEqual(model.selection, .existingChapter(tripID: "c-sug-newer"))
        XCTAssertEqual(model.selectedChapter?.coverPhotoID, "p-sug-2")
        XCTAssertEqual(model.cta, .keepInChapter(name: "Winter Coffee Map"))
        XCTAssertEqual(model.resolvedSubmission, .existingChapter(tripID: "c-sug-newer"))
        XCTAssertTrue(model.canSubmit)
        XCTAssertFalse(model.isNewChapterExpanded)
    }

    func testDefaultSelectionFallsBackToRecentThenNewChapterWhenEmpty() {
        let recentOnly = DailyPromotionPickerModel(options: [
            DailyPromotionChapterOption(id: "c-1", name: "Autumn Walk", startDate: nov14, endDate: nov22, matchesCaptureDate: false),
        ])
        XCTAssertEqual(recentOnly.selection, .existingChapter(tripID: "c-1"))
        XCTAssertTrue(recentOnly.hasChapters)
        XCTAssertTrue(recentOnly.canSubmit)

        let empty = DailyPromotionPickerModel(options: [])
        XCTAssertEqual(empty.selection, .newChapter)
        XCTAssertFalse(empty.hasChapters)
        XCTAssertTrue(empty.isNewChapterExpanded)
        XCTAssertEqual(empty.newChapterValidation, .empty)
        XCTAssertEqual(empty.cta, .keepInGeneric)
        XCTAssertNil(empty.resolvedSubmission)
        XCTAssertFalse(empty.canSubmit)
    }

    func testExplicitInitialSelectionHonoredOrFallsBackCleanly() {
        let options = [
            DailyPromotionChapterOption(id: "c-sug", name: "Suggested", startDate: day1, endDate: day5, matchesCaptureDate: true),
            DailyPromotionChapterOption(id: "c-rec", name: "Recent", startDate: nov14, endDate: nov22, matchesCaptureDate: false),
        ]

        let explicitRecent = DailyPromotionPickerModel(options: options, initialSelection: .existingChapter(tripID: "c-rec"))
        XCTAssertEqual(explicitRecent.selection, .existingChapter(tripID: "c-rec"))

        let explicitNew = DailyPromotionPickerModel(options: options, initialSelection: .newChapter, newChapterName: "Weekend")
        XCTAssertEqual(explicitNew.selection, .newChapter)
        XCTAssertEqual(explicitNew.cta, .keepInChapter(name: "Weekend"))

        let missingInitial = DailyPromotionPickerModel(options: options, initialSelection: .existingChapter(tripID: "missing"))
        XCTAssertEqual(missingInitial.selection, .existingChapter(tripID: "c-sug"))
    }

    func testNewChapterValidationAndDynamicCTA() {
        var model = DailyPromotionPickerModel(options: [
            DailyPromotionChapterOption(id: "c-1", name: "December Walk", startDate: day1, endDate: day5, matchesCaptureDate: true),
        ])

        model.selectNewChapter()
        XCTAssertTrue(model.isNewChapterExpanded)
        XCTAssertEqual(model.newChapterValidation, .empty)
        XCTAssertEqual(model.cta, .keepInGeneric)
        XCTAssertNil(model.resolvedSubmission)
        XCTAssertFalse(model.canSubmit)

        model.newChapterName = "   \n\t  "
        XCTAssertEqual(model.newChapterValidation, .empty)
        XCTAssertFalse(model.canSubmit)

        model.newChapterName = "  Winter\nTea Walk  "
        XCTAssertEqual(model.trimmedNewChapterName, "Winter Tea Walk")
        XCTAssertEqual(model.newChapterValidation, .valid("Winter Tea Walk"))
        XCTAssertEqual(model.cta, .keepInChapter(name: "Winter Tea Walk"))
        XCTAssertEqual(model.resolvedSubmission, .newChapter(name: "Winter Tea Walk"))
        XCTAssertTrue(model.canSubmit)

        let exactMax = String(repeating: "a", count: DailyPromotionPickerModel.maxNewChapterNameLength)
        model.newChapterName = exactMax
        XCTAssertEqual(model.newChapterValidation, .valid(exactMax))
        XCTAssertTrue(model.canSubmit)

        let overMax = String(repeating: "a", count: DailyPromotionPickerModel.maxNewChapterNameLength + 1)
        model.newChapterName = overMax
        XCTAssertEqual(model.newChapterValidation, .tooLong(maxLength: DailyPromotionPickerModel.maxNewChapterNameLength))
        XCTAssertEqual(model.cta, .keepInGeneric)
        XCTAssertNil(model.resolvedSubmission)
        XCTAssertFalse(model.canSubmit)
    }

    func testSelectingChaptersTypingNewNameAndSubmittingFlag() {
        var model = DailyPromotionPickerModel(options: [
            DailyPromotionChapterOption(id: "c-1", name: "First", startDate: day1, endDate: day5, matchesCaptureDate: true),
            DailyPromotionChapterOption(id: "c-2", name: "   ", startDate: nov14, endDate: nov22, matchesCaptureDate: false),
        ])

        // Unknown chapter ID is ignored.
        model.selectChapter(id: "unknown")
        XCTAssertEqual(model.selection, .existingChapter(tripID: "c-1"))

        // Chapter with blank name falls back to generic CTA while remaining submittable by ID.
        model.selectChapter(id: "c-2")
        XCTAssertEqual(model.cta, .keepInGeneric)
        XCTAssertEqual(model.resolvedSubmission, .existingChapter(tripID: "c-2"))
        XCTAssertTrue(model.canSubmit)

        // Typing a non-blank new chapter name focuses `.newChapter`.
        model.updateNewChapterName("Harbor Morning")
        XCTAssertEqual(model.selection, .newChapter)
        XCTAssertEqual(model.cta, .keepInChapter(name: "Harbor Morning"))

        // `isSubmitting` disables `canSubmit` without discarding `resolvedSubmission`.
        model.isSubmitting = true
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.resolvedSubmission, .newChapter(name: "Harbor Morning"))
    }

    func testUpdateOptionsPreservesValidSelectionOrRecoversWhenRemoved() {
        let initial = [
            DailyPromotionChapterOption(id: "c-1", name: "First", startDate: day1, endDate: day5, matchesCaptureDate: true),
            DailyPromotionChapterOption(id: "c-2", name: "Second", startDate: nov14, endDate: nov22, matchesCaptureDate: false),
        ]
        var model = DailyPromotionPickerModel(options: initial, initialSelection: .existingChapter(tripID: "c-2"))
        XCTAssertEqual(model.selection, .existingChapter(tripID: "c-2"))

        // Refresh where c-2 still exists preserves selection and picks up updated name/cover.
        model.updateOptions([
            DailyPromotionChapterOption(id: "c-1", name: "First", startDate: day1, endDate: day5, matchesCaptureDate: true),
            DailyPromotionChapterOption(id: "c-2", name: "Second Renamed", startDate: nov14, endDate: nov22, matchesCaptureDate: false, coverPhotoID: "cover-2"),
        ])
        XCTAssertEqual(model.selection, .existingChapter(tripID: "c-2"))
        XCTAssertEqual(model.selectedChapter?.name, "Second Renamed")
        XCTAssertEqual(model.selectedChapter?.coverPhotoID, "cover-2")

        // Refresh removing c-2 falls back to top suggested option.
        model.updateOptions([
            DailyPromotionChapterOption(id: "c-1", name: "First", startDate: day1, endDate: day5, matchesCaptureDate: true),
        ])
        XCTAssertEqual(model.selection, .existingChapter(tripID: "c-1"))

        // `.newChapter` stays active even when new chapters arrive.
        model.selectNewChapter()
        model.updateOptions(initial)
        XCTAssertEqual(model.selection, .newChapter)
    }
}
