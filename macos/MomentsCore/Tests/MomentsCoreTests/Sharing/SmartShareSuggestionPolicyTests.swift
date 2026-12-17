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
        // Empty or all-screenshot chapters yield 0 eligible photos -> nil.
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(id: "empty", title: "Empty", photos: []),
            couple: couple
        ))
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(
            ShareSuggestionChapterInput(
                id: "all-shots", title: "Shots",
                photos: [ShareSuggestionPhotoInput(id: "s1", isScreenshot: true, personIDs: ["me", "partner"])]
            ),
            couple: couple
        ))
    }

    func testIdenticalMeAndPartnerIDsNeverTriggerShareSuggestionOrPartnerMatch() {
        let corrupted = RecapCouplePeople(mePersonID: "same", partnerPersonID: "same")
        XCTAssertFalse(corrupted.hasValidPartner)
        XCTAssertFalse(corrupted.containsPartner(["same"]))

        let soloTrip = ShareSuggestionChapterInput(
            id: "solo", title: "Solo Walk",
            photos: [
                ShareSuggestionPhotoInput(id: "p1", personIDs: ["same"]),
                ShareSuggestionPhotoInput(id: "p2", personIDs: ["same"]),
            ]
        )
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(soloTrip, couple: corrupted))

        var strict = SmartShareSuggestionPolicy.default
        strict.requireBothInFrame = true
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(soloTrip, couple: corrupted, policy: strict))
    }

    func testSelectSuggestionTieBreakersAndStartDateFallback() {
        let oct = Date(timeIntervalSince1970: 1_792_000_000)
        let sep = Date(timeIntervalSince1970: 1_789_000_000)

        // Falls back to startDate when endDate is nil.
        let withStartOnly = ShareSuggestionChapterInput(id: "c-oct", title: "Oct", startDate: oct, photos: makePhotos(total: 4, both: 2))
        let olderEnd = ShareSuggestionChapterInput(id: "c-sep", title: "Sep", endDate: sep, photos: makePhotos(total: 4, both: 4))
        XCTAssertEqual(SmartShareSuggestionEvaluator.selectSuggestion(from: [olderEnd, withStartOnly], couple: couple)?.chapterID, "c-oct")

        // Same date: higher bothInFrameCount wins, then matchedPhotoCount, then lexicographical id.
        let moreBoth = ShareSuggestionChapterInput(id: "z-both", title: "A", endDate: oct, photos: makePhotos(total: 6, both: 3))
        let fewerBoth = ShareSuggestionChapterInput(id: "a-partner", title: "B", endDate: oct, photos: makePhotos(total: 6, partnerOnly: 4, both: 1))
        XCTAssertEqual(SmartShareSuggestionEvaluator.selectSuggestion(from: [fewerBoth, moreBoth], couple: couple)?.chapterID, "z-both")

        let idA = ShareSuggestionChapterInput(id: "a-id", title: "A", endDate: oct, photos: makePhotos(total: 6, both: 2))
        let idB = ShareSuggestionChapterInput(id: "b-id", title: "B", endDate: oct, photos: makePhotos(total: 6, both: 2))
        XCTAssertEqual(SmartShareSuggestionEvaluator.selectSuggestion(from: [idB, idA], couple: couple)?.chapterID, "a-id")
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

    func testRequireBothInFrameToggleAndPromptCopyMatching() {
        let partnerOnlyTrip = ShareSuggestionChapterInput(
            id: "ch-p", title: "Portraits", photos: makePhotos(total: 5, partnerOnly: 3, both: 0)
        )
        let partnerSuggestion = SmartShareSuggestionEvaluator.evaluate(partnerOnlyTrip, couple: couple)
        XCTAssertNotNil(partnerSuggestion)
        XCTAssertEqual(partnerSuggestion?.promptKey, "Your sweetheart is in “%@”. Share this chapter?")
        XCTAssertEqual(partnerSuggestion?.policy.dismissActionKey, "No Thanks")
        XCTAssertEqual(
            partnerSuggestion?.policy.privacyNoteKey,
            "Matched by on-device face recognition only. Nothing syncs with your partner until you confirm."
        )

        let togetherTrip = ShareSuggestionChapterInput(
            id: "ch-b", title: "Kyoto", photos: makePhotos(total: 5, partnerOnly: 1, both: 2)
        )
        let togetherSuggestion = SmartShareSuggestionEvaluator.evaluate(togetherTrip, couple: couple)
        XCTAssertEqual(togetherSuggestion?.promptKey, "You’re both in “%@”. Share this chapter?")

        var strict = SmartShareSuggestionPolicy.default
        strict.requireBothInFrame = true
        XCTAssertNil(SmartShareSuggestionEvaluator.evaluate(partnerOnlyTrip, couple: couple, policy: strict))
    }
}
