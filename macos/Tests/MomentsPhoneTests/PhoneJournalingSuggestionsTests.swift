import Foundation
import MomentsCore
import XCTest
@testable import MomentsPhone

/// Unit tests for Product #24 (`PhoneJournalingSuggestions` availability,
/// provisioning-profile entitlement parsing, and non-auto-saving draft prefill
/// integration with `RecentWriteDraftSession`).
final class PhoneJournalingSuggestionsTests: XCTestCase {
    private func fakeMobileProvision(entitlementsBody: String) -> Data {
        let prefix = Data([0x30, 0x82, 0x01, 0x00, 0x06, 0x09])
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Name</key>
            <string>Synthetic Test Profile</string>
            <key>Entitlements</key>
            <dict>
        \(entitlementsBody)
            </dict>
        </dict>
        </plist>
        """
        let suffix = Data([0x31, 0x00, 0x00])
        return prefix + Data(plist.utf8) + suffix
    }

    // MARK: - Provisioning profile entitlement parsing

    func testProvisioningProfileWithSuggestionsArrayAllowsEntry() {
        let data = fakeMobileProvision(entitlementsBody: """
            <key>com.apple.developer.journal.allow</key>
            <array>
                <string>suggestions</string>
            </array>
        """)
        XCTAssertTrue(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: data))
    }

    func testProvisioningProfileWithBooleanTrueAllowsEntry() {
        let data = fakeMobileProvision(entitlementsBody: """
            <key>com.apple.developer.journal.allow</key>
            <true/>
        """)
        XCTAssertTrue(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: data))
    }

    func testProvisioningProfileWithoutEntitlementOrEmptyArrayHidesEntry() {
        let missing = fakeMobileProvision(entitlementsBody: """
            <key>aps-environment</key>
            <string>development</string>
        """)
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: missing))

        let emptyArray = fakeMobileProvision(entitlementsBody: """
            <key>com.apple.developer.journal.allow</key>
            <array/>
        """)
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: emptyArray))

        let wrongValue = fakeMobileProvision(entitlementsBody: """
            <key>com.apple.developer.journal.allow</key>
            <array>
                <string>other</string>
            </array>
        """)
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: wrongValue))
    }

    func testCorruptProvisioningProfileDataReturnsFalseWithoutCrashing() {
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: Data()))
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: Data("not a plist".utf8)))
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.entitlementAllowsSuggestions(inProvisioningProfileData: Data("<plist>broken</plist>".utf8)))
    }

    func testSimulatorBuildReportsUnavailableByDefault() {
        #if targetEnvironment(simulator)
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.isAvailable(bundle: .main, isPhoneIdiom: true))
        #endif
    }

    @MainActor
    func testRepeatedAvailabilityReadsHitProcessCache() {
        PhoneJournalingSuggestionsAvailability.resetCachedAvailabilityForTesting()
        defer { PhoneJournalingSuggestionsAvailability.resetCachedAvailabilityForTesting() }

        var trueEvaluations = 0
        for _ in 0..<4 {
            let value = PhoneJournalingSuggestionsAvailability.cachedAvailability {
                trueEvaluations += 1
                return true
            }
            XCTAssertTrue(value)
        }
        XCTAssertEqual(trueEvaluations, 1)
        XCTAssertTrue(PhoneJournalingSuggestionsAvailability.current)

        PhoneJournalingSuggestionsAvailability.resetCachedAvailabilityForTesting()
        var falseEvaluations = 0
        for _ in 0..<4 {
            let value = PhoneJournalingSuggestionsAvailability.cachedAvailability {
                falseEvaluations += 1
                return false
            }
            XCTAssertFalse(value)
        }
        XCTAssertEqual(falseEvaluations, 1)
        XCTAssertFalse(PhoneJournalingSuggestionsAvailability.current)
    }

    // MARK: - Draft session integration (editable prefill, never auto-save)

    func testSuggestionPrefillUpdatesEditableDraftWithoutAutoSaving() {
        var session = RecentWriteDraftSession(initialText: "")
        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(
                title: "Morning coffee by the canal",
                placeName: "Canal Bakery",
                cityName: "Amsterdam"
            ),
            locale: Locale(identifier: "en_US")
        )

        session.applySuggestionPrefill(prefill)

        XCTAssertEqual(session.text, "Morning coffee by the canal · Canal Bakery, Amsterdam")
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertTrue(session.canCommit)
        // Must never auto-save an unedited suggestion prefill when backgrounded.
        XCTAssertNil(session.handleBackground())
        XCTAssertFalse(session.didBackgroundFlush)
        // Closing asks before discarding, and discarding writes nothing.
        XCTAssertEqual(session.handleCloseTap(), .askConfirmation)
        XCTAssertNil(session.handleDiscard())
        XCTAssertNil(session.handleDisappear())
    }

    func testSuggestionPrefillCanBeEditedAndExplicitlySaved() {
        var session = RecentWriteDraftSession(initialText: "Started raining at noon.")
        let prefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(
                title: "Walk across the bridge",
                cityName: "Porto"
            ),
            locale: Locale(identifier: "en_US")
        )

        session.applySuggestionPrefill(prefill)
        XCTAssertEqual(session.text, "Started raining at noon.\n\nWalk across the bridge · Porto")

        // User edits the prefilled draft, then taps Done.
        session.text += " Stopped for warm pastries."
        let commit = session.handleCommit()
        XCTAssertEqual(
            commit,
            .init(
                savedText: "Started raining at noon.\n\nWalk across the bridge · Porto Stopped for warm pastries.",
                playsSentFeedback: true
            )
        )
    }

    func testEmptySuggestionPrefillLeavesSessionUnchanged() {
        var session = RecentWriteDraftSession(initialText: "")
        let emptyPrefill = JournalingSuggestionDraftBuilder.prefill(
            from: JournalingSuggestionInput(),
            locale: Locale(identifier: "en_US")
        )

        session.applySuggestionPrefill(emptyPrefill)
        XCTAssertEqual(session.text, "")
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertFalse(session.canCommit)
    }
}
