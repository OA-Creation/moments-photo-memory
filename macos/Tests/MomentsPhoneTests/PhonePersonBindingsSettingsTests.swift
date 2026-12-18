import Foundation
import MomentsCore
import SwiftData
import XCTest
@testable import MomentsPhone

/// Unit tests for S6-iOS: `PhoneDailyStore` circle projection and person-binding
/// CRUD + sync notifications, `PhoneRouter` Settings subpage routing, and
/// `PersonBindingSettingsView` display helpers. Synthetic in-memory stores only.
@MainActor
final class PhonePersonBindingsSettingsTests: XCTestCase {
    func testPhoneDailyStoreProjectsCirclesAndPersistsPersonBindingsWithSyncHooks() throws {
        var savedBatches: [Set<SyncRecordKey>] = []
        var deletedBatches: [Set<SyncRecordKey>] = []
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty { savedBatches.append(saved) }
                if !deleted.isEmpty { deletedBatches.append(deleted) }
            },
            dailyCirclesEnabled: { true }
        )

        let context = session.container.mainContext
        context.insert(DailyCircle(
            id: SyncModelCoding.coupleCircleID,
            zoneName: "moments-shared",
            name: "Couple Internal",
            kind: .direct
        ))
        context.insert(DailyCircle(
            id: "c-friends",
            zoneName: "moments-circle-c-friends",
            name: "Friends",
            kind: .group
        ))
        context.insert(DailyCircle(
            id: "c-family",
            zoneName: "moments-circle-c-family",
            name: "Family",
            kind: .group
        ))
        try context.save()
        session.daily.refresh()

        // Couple marker is excluded; friend circles are projected alphabetically when lastSentAt is nil.
        XCTAssertEqual(session.daily.bindingCircles.map(\.id), ["c-family", "c-friends"])
        XCTAssertEqual(session.daily.circleName(for: "c-friends"), "Friends")

        // Binding `.me` must fail cleanly.
        XCTAssertThrowsError(
            try session.daily.setPersonBinding(
                for: "p-me",
                target: .partner,
                autoSend: true,
                relation: .kind(.me)
            )
        ) { error in
            XCTAssertEqual(error as? PersonBindingValidationError, .cannotBindSelf)
        }
        XCTAssertTrue(session.daily.personBindings.isEmpty)

        let bindingSyncKey = SyncRecordKey(.peopleGroup, CrossDeviceSyncKeys.personRecipientBindingsRecordID)

        // Partner binding allows autoSend and schedules own-zone sync.
        try session.daily.setPersonBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relation: .kind(.partner)
        )
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.target, .partner)
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.autoSend, true)
        XCTAssertEqual(savedBatches.last, [bindingSyncKey])

        // Toggle partner autoSend off.
        try session.daily.setPartnerAutoSend(false, for: "p-partner", relation: .kind(.partner))
        XCTAssertEqual(session.daily.binding(for: "p-partner")?.autoSend, false)

        // Non-partner binding forces autoSend false even if requested true.
        try session.daily.setPersonBinding(
            for: "p-friend",
            target: .circle("c-friends"),
            autoSend: true,
            relation: .kind(.friend)
        )
        XCTAssertEqual(session.daily.binding(for: "p-friend")?.target, .circle("c-friends"))
        XCTAssertEqual(session.daily.binding(for: "p-friend")?.autoSend, false)

        // Removing one binding while another remains notifies as a save (not full deletion).
        let savedCountBeforePartialDelete = savedBatches.count
        session.daily.removePersonBinding(for: "p-friend")
        XCTAssertNil(session.daily.binding(for: "p-friend"))
        XCTAssertEqual(savedBatches.count, savedCountBeforePartialDelete + 1)
        XCTAssertTrue(deletedBatches.isEmpty)

        // Removing the last binding notifies deletion of the synced decision record.
        session.daily.removePersonBinding(for: "p-partner")
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertEqual(deletedBatches.last, [bindingSyncKey])
    }

    func testDailyCirclesFlagOffBlocksBindingReadsWritesAndClearsState() throws {
        var flagEnabled = false
        var saveCount = 0
        let session = try PhoneSession.openInMemory(
            scenario: .threeChapters,
            startsStore: false,
            onLocalSave: { saved, deleted in
                if !saved.isEmpty || !deleted.isEmpty { saveCount += 1 }
            },
            dailyCirclesEnabled: { flagEnabled }
        )

        let context = session.container.mainContext
        context.insert(DailyCircle(
            id: "c-friends",
            zoneName: "moments-circle-c-friends",
            name: "Friends",
            kind: .group
        ))
        try context.save()

        // Flag OFF: refresh reads nothing, getters return nil, and mutations neither persist nor notify sync.
        session.daily.refresh()
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertNil(session.daily.circleName(for: "c-friends"))
        XCTAssertNil(session.daily.binding(for: "p-partner"))

        let setResult = try session.daily.setPersonBinding(
            for: "p-partner",
            target: .partner,
            autoSend: true,
            relation: .kind(.partner)
        )
        XCTAssertTrue(setResult.isEmpty)
        XCTAssertEqual(saveCount, 0)
        XCTAssertTrue(PersonBindingStore.bindings(LibraryDecisions.shared).isEmpty)

        let toggleResult = try session.daily.setPartnerAutoSend(true, for: "p-partner", relation: .kind(.partner))
        XCTAssertTrue(toggleResult.isEmpty)
        XCTAssertEqual(saveCount, 0)

        let removeResult = session.daily.removePersonBinding(for: "p-partner")
        XCTAssertTrue(removeResult.isEmpty)
        XCTAssertEqual(saveCount, 0)

        // Flip flag ON -> populates circles & bindings -> flip OFF -> refresh clears them cleanly.
        flagEnabled = true
        session.daily.refresh()
        XCTAssertEqual(session.daily.bindingCircles.map(\.id), ["c-friends"])
        XCTAssertEqual(session.daily.circleName(for: "c-friends"), "Friends")
        try session.daily.setPersonBinding(for: "p-partner", target: .partner, autoSend: true, relation: .kind(.partner))
        XCTAssertNotNil(session.daily.binding(for: "p-partner"))
        let savedWhileOn = saveCount

        flagEnabled = false
        let revisionBeforeClear = session.daily.bindingsRevision
        session.daily.refresh()
        XCTAssertTrue(session.daily.bindingCircles.isEmpty)
        XCTAssertTrue(session.daily.personBindings.isEmpty)
        XCTAssertNil(session.daily.binding(for: "p-partner"))
        XCTAssertNil(session.daily.circleName(for: "c-friends"))
        XCTAssertGreaterThan(session.daily.bindingsRevision, revisionBeforeClear)

        // Mutations remain blocked after flipping OFF (persisted store stays untouched, no new sync notification).
        _ = session.daily.removePersonBinding(for: "p-partner")
        XCTAssertEqual(saveCount, savedWhileOn)
        XCTAssertNotNil(PersonBindingStore.bindings(LibraryDecisions.shared).binding(for: "p-partner"))
        // Clean up seeded decision key so sibling tests start empty.
        PersonBindingStore.save(PersonRecipientBindings(), defaults: LibraryDecisions.shared)
    }

    func testPhoneRouterConsumesPendingPersonBindingsSettingsRequestOnce() {
        let router = PhoneRouter()
        XCTAssertFalse(router.isShowingSettings)
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())

        router.showPersonBindingsSettings()
        XCTAssertTrue(router.isShowingSettings)
        XCTAssertEqual(router.consumePendingSettingsSubpageRequest(), .personBindings)
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())

        router.showSettings()
        XCTAssertNil(router.consumePendingSettingsSubpageRequest())
    }

    func testTargetDisplayNameUsesUsTwoAndCircleNameFallback() {
        XCTAssertEqual(
            PersonBindingSettingsView.targetDisplayName(.partner, circleName: nil),
            String(localized: "Us two", table: "Settings")
        )
        XCTAssertEqual(
            PersonBindingSettingsView.targetDisplayName(.circle("c-1"), circleName: "Friends"),
            "Friends"
        )
        XCTAssertEqual(
            PersonBindingSettingsView.targetDisplayName(.circle("c-missing"), circleName: nil),
            String(localized: "Circle", table: "Settings")
        )
    }
}
