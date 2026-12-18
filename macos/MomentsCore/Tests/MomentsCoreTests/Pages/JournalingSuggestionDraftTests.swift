import Foundation
import XCTest
@testable import MomentsCore

final class JournalingSuggestionDraftTests: XCTestCase {
    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int = 12) -> Date {
        let components = DateComponents(
            calendar: utcCalendar,
            timeZone: utcCalendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour
        )
        return utcCalendar.date(from: components)!
    }

    // MARK: - Prefill mapping

    func testTitlePlaceAndCityOnSameDayBuildsGentleStartingLineWithoutRepeatingDate() {
        let sheetDay: Date = makeDate(year: 2026, month: 12, day: 3, hour: 9)
        let suggestionDate: Date = makeDate(year: 2026, month: 12, day: 3, hour: 17)
        let input = JournalingSuggestionInput(
            title: "Sunset walk",
            placeName: "Harbor Café",
            cityName: "Lisbon",
            date: suggestionDate
        )

        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: input,
            sheetDayDate: sheetDay,
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(prefill.startingLine, "Sunset walk")
        XCTAssertEqual(prefill.placeHint, "Harbor Café, Lisbon")
        XCTAssertEqual(prefill.dateHint, "Dec 3")
        XCTAssertFalse(prefill.isDifferentDay)
        XCTAssertEqual(prefill.draftText, "Sunset walk · Harbor Café, Lisbon")
        XCTAssertEqual(prefill.contextHintSummary, "Harbor Café, Lisbon · Dec 3")
    }

    func testDifferentDaySuggestionIncludesDateHintInDraftText() {
        let sheetDay: Date = makeDate(year: 2026, month: 12, day: 3)
        let earlierDay: Date = makeDate(year: 2026, month: 12, day: 1)
        let input = JournalingSuggestionInput(
            title: "Evening concert",
            placeName: "Elbphilharmonie",
            cityName: "Hamburg",
            date: earlierDay
        )

        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: input,
            sheetDayDate: sheetDay,
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertTrue(prefill.isDifferentDay)
        XCTAssertEqual(prefill.dateHint, "Dec 1")
        XCTAssertEqual(prefill.draftText, "Evening concert · Elbphilharmonie, Hamburg · Dec 1")
    }

    func testPlaceAlreadyMentionedInTitleIsNotDuplicated() {
        let sheetDay: Date = makeDate(year: 2026, month: 11, day: 18)
        let input = JournalingSuggestionInput(
            title: "Morning walk in Kyoto",
            placeName: "Philosopher's Path",
            cityName: "Kyoto",
            date: sheetDay
        )

        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: input,
            sheetDayDate: sheetDay,
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(prefill.placeHint, "Philosopher's Path, Kyoto")
        XCTAssertEqual(prefill.draftText, "Morning walk in Kyoto · Philosopher's Path")
    }

    func testFullPlaceAlreadyInsideTitleProducesCleanTitleOnly() {
        let sheetDay: Date = makeDate(year: 2026, month: 11, day: 18)
        let input = JournalingSuggestionInput(
            title: "Afternoon at Harbor Café",
            placeName: "Harbor Café",
            cityName: "Harbor Café",
            date: sheetDay
        )

        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: input,
            sheetDayDate: sheetDay,
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(prefill.placeHint, "Harbor Café")
        XCTAssertEqual(prefill.draftText, "Afternoon at Harbor Café")
    }

    func testReflectionPromptTakesPriorityOverGenericTitle() {
        let input = JournalingSuggestionInput(
            title: "Reflection",
            reflectionPrompt: "  What small moment\n felt worth keeping today?  "
        )

        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: input,
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(prefill.startingLine, "What small moment felt worth keeping today?")
        XCTAssertEqual(prefill.draftText, "What small moment felt worth keeping today?")
    }

    func testSongAndWorkoutFallbacksWorkWhenTitleIsBlank() {
        let songPrefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(
                title: "   ",
                mediaTitle: "Clair de Lune",
                mediaArtist: "Debussy"
            ),
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(songPrefill.startingLine, "Clair de Lune — Debussy")
        XCTAssertEqual(songPrefill.draftText, "Clair de Lune — Debussy")

        let workoutPrefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(
                placeName: "Riverside Park",
                workoutName: "Evening Walk"
            ),
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(workoutPrefill.startingLine, "Evening Walk")
        XCTAssertEqual(workoutPrefill.draftText, "Evening Walk · Riverside Park")
    }

    func testDateOnlySuggestionStillProducesEditableHint() {
        let day: Date = makeDate(year: 2026, month: 12, day: 3)
        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(date: day),
            sheetDayDate: day,
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertNil(prefill.startingLine)
        XCTAssertNil(prefill.placeHint)
        XCTAssertEqual(prefill.dateHint, "Dec 3")
        XCTAssertEqual(prefill.draftText, "Dec 3")
    }

    func testEmptySuggestionProducesEmptyPrefill() {
        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(title: " \n\t ", placeName: "  "),
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertTrue(prefill.isEmpty)
        XCTAssertEqual(prefill.draftText, "")
        XCTAssertNil(prefill.contextHintSummary)
    }

    // MARK: - Merging into existing editable drafts

    func testMergeIntoEmptyOrWhitespaceDraftSetsDraftText() {
        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(title: "Tea by the window", cityName: "Kyoto"),
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(JournalingSuggestionDraftBuilder.merge(prefill: prefill, into: ""), "Tea by the window · Kyoto")
        XCTAssertEqual(JournalingSuggestionDraftBuilder.merge(prefill: prefill, into: "  \n "), "Tea by the window · Kyoto")
    }

    func testMergeIntoExistingDraftAppendsWithoutOverwritingUserWords() {
        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(title: "Tea by the window", cityName: "Kyoto"),
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )

        let merged: String = JournalingSuggestionDraftBuilder.merge(
            prefill: prefill,
            into: "Rain started right after lunch.\n"
        )
        XCTAssertEqual(merged, "Rain started right after lunch.\n\nTea by the window · Kyoto")

        // Picking the same suggestion again is idempotent.
        XCTAssertEqual(JournalingSuggestionDraftBuilder.merge(prefill: prefill, into: merged), merged)
    }

    func testMergeEmptyPrefillLeavesExistingDraftUntouched() {
        let empty = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(),
            calendar: utcCalendar,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(
            JournalingSuggestionDraftBuilder.merge(prefill: empty, into: "Already written."),
            "Already written."
        )
    }

    // MARK: - Availability rules

    func testAvailabilityHidesEntryOnSimulatorOlderOSMissingFrameworkOrMissingEntitlement() {
        // Simulator is always hidden.
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: true,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: true,
            hasSignedEntitlementContext: true
        ))

        // Framework unavailable is always hidden.
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: false,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: true,
            hasSignedEntitlementContext: true
        ))

        // Older iOS is always hidden.
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: false,
            isPhoneIdiom: true,
            profileAllowsSuggestions: true,
            hasSignedEntitlementContext: true
        ))

        // Non-iPhone idiom is always hidden.
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: false,
            profileAllowsSuggestions: true,
            hasSignedEntitlementContext: true
        ))

        // Provisioning profile present without the entitlement hides the entry.
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: false,
            hasSignedEntitlementContext: true
        ))

        // Unentitled binary stays hidden even when the provisioning profile
        // allowlist advertises com.apple.developer.journal.allow (e.g. .dev
        // builds with empty MOMENTS_PHONE_ENTITLEMENTS).
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: true,
            hasSignedEntitlementContext: false
        ))

        // No provisioning profile and unsigned context hides the entry.
        XCTAssertFalse(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: nil,
            hasSignedEntitlementContext: false
        ))
    }

    func testAvailabilityShowsEntryOnlyOnSupportedEntitledDevice() {
        // Entitled device build with embedded profile granting com.apple.developer.journal.allow.
        XCTAssertTrue(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: true,
            hasSignedEntitlementContext: true
        ))

        // App Store build (no embedded profile) signed with release entitlements.
        XCTAssertTrue(JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: true,
            isSimulator: false,
            osSupported: true,
            isPhoneIdiom: true,
            profileAllowsSuggestions: nil,
            hasSignedEntitlementContext: true
        ))
    }
}
