import Foundation
import XCTest
@testable import MomentsCore

final class SmartShareSuggestionPolicyTests: XCTestCase {
    private let couple = RecapCouplePeople(mePersonID: "me", partnerPersonID: "partner")

    private func makePhotos(total: Int, partnerOnly: Int = 0, both: Int = 0) -> [ShareSuggestionPhotoInput] {
        var photos: [ShareSuggestionPhotoInput] = []
        for i in 0..<both {
            photos.append(ShareSuggestionPhotoInput(id: "b-\(i)", personIDs: ["me", "partner"]))
        }
        for i in 0..<partnerOnly {
            photos.append(ShareSuggestionPhotoInput(id: "p-\(i)", personIDs: ["partner"]))
        }
        for i in 0..<max(0, total - both - partnerOnly) {
            photos.append(ShareSuggestionPhotoInput(id: "s-\(i)", personIDs: ["me"]))
        }
        return photos
    }

    func testThresholdsCountAndRatioBoundaries() {
        // 1 / 7 = 14.28% (< 15%) and count = 1 (< 2) -> nil
        let belowBoth = ShareSuggestionChapterInput(id: "c1", title: "Short Walk", photos: makePhotos(total: 7, both: 1))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(belowBoth, couple: couple))

        // 1 / 6 = 16.67% (>= 15%) -> suggests via ratioThreshold
        let byRatio = ShareSuggestionChapterInput(id: "c2", title: "Weekend", photos: makePhotos(total: 6, both: 1))
        let ratioResult = SmartShareSuggestionEvaluator.evaluate(byRatio, couple: couple)
        XCTAssertEqual(ratioResult?.trigger, .ratioThreshold)
        XCTAssertEqual(ratioResult?.requiresUserConfirmation, true)
        XCTAssertEqual(ratioResult?.policy.stringTable, "Review")

        // 2 / 100 = 2% (< 15%) and count = 2 (>= 2) -> suggests via countThreshold
        let byCount = ShareSuggestionChapterInput(id: "c3", title: "Kyoto Autumn", photos: makePhotos(total: 100, partnerOnly: 1, both: 1))
        let countResult = SmartShareSuggestionEvaluator.evaluate(byCount, couple: couple)
        XCTAssertEqual(countResult?.trigger, .countThreshold)
        XCTAssertEqual(countResult?.matchedPhotoCount, 2)
        XCTAssertEqual(countResult?.bothInFrameCount, 1)

        // Exact 3 / 20 = 15.0% -> meets both thresholds
        let exact15 = ShareSuggestionChapterInput(id: "c4", title: "Lisbon", photos: makePhotos(total: 20, both: 3))
        XCTAssertEqual(SmartShareSuggestionEvaluator.evaluate(exact15, couple: couple)?.trigger, .countAndRatioThreshold)
    }

    func testScreenshotsAndDeletedPhotosAreExcludedFromCountsAndDenominator() {
        var photos = makePhotos(total: 10, partnerOnly: 0, both: 0)
        photos.append(ShareSuggestionPhotoInput(id: "shot-1", isScreenshot: true, personIDs: ["me", "partner"]))
        photos.append(ShareSuggestionPhotoInput(id: "del-1", isDeleted: true, personIDs: ["me", "partner"]))
        let ignoredMatches = ShareSuggestionChapterInput(id: "c1", title: "Only Shots", photos: photos)
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(ignoredMatches, couple: couple))

        // 1 real match + 6 screenshots -> eligible denominator is 1 (100% >= 15%)
        var smallReal: [ShareSuggestionPhotoInput] = [
            ShareSuggestionPhotoInput(id: "real-1", personIDs: ["partner"])
        ]
        for i in 0..<6 {
            smallReal.append(ShareSuggestionPhotoInput(id: "shot-\(i)", isScreenshot: true))
        }
        let chapter = ShareSuggestionChapterInput(id: "c2", title: "Mini", photos: smallReal)
        let suggestion = SmartShareSuggestionEvaluator.evaluate(chapter, couple: couple)
        XCTAssertEqual(suggestion?.eligiblePhotoCount, 1)
        XCTAssertEqual(suggestion?.matchedPhotoCount, 1)
    }

    func testGuardsSharedDeletedNonTripUnavailableAndMissingPartner() {
        let basePhotos = makePhotos(total: 5, both: 3)

        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "shared", title: "Shared", isShared: true, photos: basePhotos),
            couple: couple
        ))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "del", title: "Deleted", isDeleted: true, photos: basePhotos),
            couple: couple
        ))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "daily", title: "Daily", kind: .daily, photos: basePhotos),
            couple: couple
        ))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "work", title: "Work", kind: .businessTrip, photos: basePhotos),
            couple: couple
        ))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "trip", title: "Trip", photos: basePhotos),
            couple: couple, isSharingAvailable: false
        ))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "trip", title: "Trip", photos: basePhotos),
            couple: RecapCouplePeople(mePersonID: "me", partnerPersonID: nil)
        ))
    }

    func testPermanentDismissalAndSingleSlotSelectionOrder() {
        let oct = Date(timeIntervalSince1970: 1_792_000_000)
        let jul = Date(timeIntervalSince1970: 1_784_000_000)

        let older = ShareSuggestionChapterInput(id: "ch-jul", title: "Kamakura", endDate: jul, photos: makePhotos(total: 10, both: 4))
        let newer = ShareSuggestionChapterInput(id: "ch-oct", title: "Kyoto", endDate: oct, photos: makePhotos(total: 10, both: 2))

        let first = SmartShareSuggestionEvaluator.selectSuggestion(from: [older, newer], couple: couple)
        XCTAssertEqual(first?.chapterID, "ch-oct")

        // User taps "Not Now" on Kyoto -> permanently remembered; next eligible trip takes the single slot.
        let dismissed = SmartShareSuggestionEvaluator.recordDismissal(chapterID: "ch-oct", into: [])
        let second = SmartShareSuggestionEvaluator.selectSuggestion(
            from: [older, newer], couple: couple, dismissedChapterIDs: dismissed
        )
        XCTAssertEqual(second?.chapterID, "ch-jul")

        let allDismissed = SmartShareSuggestionEvaluator.recordDismissal(chapterID: "ch-jul", into: dismissed)
        XCTAssertNil(SmartShareSuggestionEvaluator.selectSuggestion(
            from: [older, newer], couple: couple, dismissedChapterIDs: allDismissed
        ))
    }

    func testRequireBothInFrameToggleFlipsMatchingInOnePlace() {
        let partnerOnlyTrip = ShareSuggestionChapterInput(
            id: "ch-p", title: "Portraits", photos: makePhotos(total: 5, partnerOnly: 3, both: 0)
        )
        XCTAssertNotNil(SmartShareSuggestionEvaluator.evaluate(partnerOnlyTrip, couple: couple))

        var strict = SmartShareSuggestionPolicy.default
        strict.requireBothInFrame = true
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(partnerOnlyTrip, couple: couple, policy: strict))
    }
}
